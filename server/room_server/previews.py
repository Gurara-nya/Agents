"""Bounded previews for native clients. All document text is returned as data."""

from __future__ import annotations

import codecs
import csv
import io
import itertools
import math
import mimetypes
import posixpath
import re
import threading
import zipfile
from pathlib import Path

import pypdfium2 as pdfium
from defusedxml import ElementTree as xml
from defusedxml.common import DefusedXmlException
from PIL import Image, ImageOps

from .file_store import TEXT_LIMIT, ApiError, number

OFFICE_MEMBER_LIMIT = 8 * 1024**2
DOCUMENT_LIMIT = 64 * 1024**2
IMAGE_PIXELS = 32_000_000
PREVIEW_CHARS = 65536
PDF_LOCK = threading.Lock()  # PDFium permits calls from only one thread at a time.
FORMATS = {
    "image": "png jpg jpeg jfif webp gif bmp tif tiff ico avif",
    "audio": "mp3 wav ogg oga opus flac m4a aac",
    "video": "mp4 m4v webm ogv mov mkv avi",
    "pdf": "pdf",
    "document": "docx",
    "workbook": "xlsx",
    "slides": "pptx",
    "archive": "zip",
    "table": "csv tsv",
    "markdown": "md markdown mdx",
    "code": "py js jsx ts tsx json jsonl ndjson yaml yml toml ini cfg conf css scss html htm svg xml c h cpp cxx hpp cs java go rs dart sql sh ps1 bat cmd rb php tex vue diff patch",
    "text": "txt log out rst readme gitignore gitattributes env properties",
}
EXTENSIONS = {x: k for k, values in FORMATS.items() for x in values.split()}
MIMES = {
    "wav": "audio/wav",
    "oga": "audio/ogg",
    "opus": "audio/ogg",
    "m4a": "audio/mp4",
    "mp3": "audio/mpeg",
    "aac": "audio/aac",
    "ogv": "video/ogg",
    "webm": "video/webm",
    "mkv": "video/x-matroska",
    "m4v": "video/mp4",
    "mp4": "video/mp4",
    "mov": "video/quicktime",
    "svg": "image/svg+xml",
    "md": "text/markdown",
    "ts": "text/plain",
    "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
}
ENCODINGS = {"utf-8", "utf-8-sig", "utf-16", "utf-16-le", "utf-16-be", "gb18030", "windows-1252"}


def classify(name):
    ext = name.rsplit(".", 1)[-1].lower()
    kind = EXTENSIONS.get(
        ext, "text" if name.lower() in ("readme", "license", "dockerfile", "makefile") else "binary"
    )
    return kind, MIMES.get(ext) or mimetypes.guess_type(name)[0] or "application/octet-stream"


def read_text(path, encoding=None):
    with path.open("rb") as f:
        raw = f.read(TEXT_LIMIT + 1)
    more = len(raw) > TEXT_LIMIT
    raw = raw[:TEXT_LIMIT]
    if encoding and encoding not in ENCODINGS:
        raise ApiError(400, "unsupported_encoding", "不支持所选文本编码")
    candidates = (
        [encoding]
        if encoding
        else (
            ["utf-16"]
            if raw.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE))
            else ["utf-8-sig"]
            if raw.startswith(codecs.BOM_UTF8)
            else ["utf-8", "gb18030"]
        )
    )
    for enc in candidates:
        try:
            value = codecs.getincrementaldecoder(enc)(errors="strict").decode(raw, final=not more)
            if any(ord(c) < 9 or 13 < ord(c) < 32 for c in value[:8192]):
                continue
            return value, enc, more
        except (UnicodeError, ValueError):
            continue
    raise ApiError(415, "not_text", "无法按支持的文本编码读取，可下载原文件")


def _local(tag):
    return tag.rsplit("}", 1)[-1]


def _nodes(element, tag):
    return (e for e in element.iter() if _local(e.tag) == tag)


def _text(element):
    return "".join(t.text or "" for t in _nodes(element, "t"))


class Office:
    def __init__(self, archive):
        self.z = archive

    def tree(self, part):
        try:
            info = self.z.getinfo(part)
        except KeyError:
            raise ApiError(422, "invalid_document", "文档缺少必要的内部部件") from None
        if info.file_size > OFFICE_MEMBER_LIMIT:
            raise ApiError(413, "preview_limit", "Office 部件超出预览大小上限")
        return xml.fromstring(self.z.read(info), forbid_dtd=True)

    def linked(self, base, tag):
        folder, filename = posixpath.split(base)
        rels = self.tree(posixpath.join(folder, "_rels", filename + ".rels"))
        targets = {}
        for rel in rels:
            if rel.get("TargetMode") == "External":
                continue
            target = rel.get("Target", "")
            path = posixpath.normpath(
                target.lstrip("/") if target.startswith("/") else posixpath.join(folder, target)
            )
            if path.startswith("../") or "\\" in path or ":" in path:
                continue
            targets[rel.get("Id")] = path
        result = []
        for elem in _nodes(self.tree(base), tag):
            rid = next((v for k, v in elem.attrib.items() if k.endswith("}id")), None)
            if rid in targets:
                result.append((elem.get("name") or str(len(result) + 1), targets[rid]))
        return result

    def document(self, offset, limit):
        body = next(_nodes(self.tree("word/document.xml"), "body"), None)
        if body is None:
            raise ApiError(422, "invalid_document", "Word 文档缺少正文")

        def blocks():
            for node in body:
                if _local(node.tag) == "p":
                    yield "paragraph", node
                elif _local(node.tag) == "tbl":
                    for row in _nodes(node, "tr"):
                        yield "tableRow", row

        values = []
        total = 0
        for kind, node in blocks():
            if offset <= total < offset + limit:
                values.append(
                    {"type": kind, "text": _text(node)[:8192]}
                    if kind == "paragraph"
                    else {
                        "type": kind, "cells": [_text(c)[:512] for c in itertools.islice(_nodes(node, "tc"), 48)]
                    }
                )
            total += 1
        return {
            "blocks": values,
            "offset": offset,
            "total": total,
            "nextOffset": offset + limit if offset + limit < total else None,
        }

    def workbook(self, index, offset, limit):
        sheets = self.linked("xl/workbook.xml", "sheet")
        if index >= len(sheets):
            raise ApiError(400, "page_out_of_range", "工作表索引越界", count=len(sheets))
        shared = (
            [_text(s) for s in _nodes(self.tree("xl/sharedStrings.xml"), "si")]
            if "xl/sharedStrings.xml" in self.z.namelist()
            else []
        )
        root = self.tree(sheets[index][1])
        data = next(_nodes(root, "sheetData"), [])
        rows = []
        total = 0
        for row in data:
            if _local(row.tag) != "row":
                continue
            pos = total
            total += 1
            if pos < offset or pos >= offset + limit:
                continue
            values = []
            for cell in row:
                if _local(cell.tag) != "c":
                    continue
                letters = re.match(r"[A-Z]+", cell.get("r", ""))
                col = 0
                if letters:
                    for c in letters[0]:
                        col = col * 26 + ord(c) - 64
                else:
                    col = len(values) + 1
                if col < 1 or col > 48:
                    continue
                while len(values) < col:
                    values.append("")
                value = next(_nodes(cell, "v"), None)
                raw = value.text or "" if value is not None else ""
                formula = next(_nodes(cell, "f"), None)
                if formula is not None and formula.text:
                    raw = "=" + formula.text
                elif cell.get("t") == "s":
                    idx = int(raw)
                    if not 0 <= idx < len(shared):
                        raise ValueError("invalid shared string index")
                    raw = shared[idx]
                elif cell.get("t") == "inlineStr":
                    raw = _text(cell)
                elif cell.get("t") == "b":
                    raw = "TRUE" if raw == "1" else "FALSE"
                values[col - 1] = str(raw)[:512]
            rows.append({"number": int(row.get("r", pos + 1)), "cells": values})
        return {
            "sheet": index,
            "sheets": [n for n, _ in sheets],
            "rows": rows,
            "offset": offset,
            "total": total,
            "nextOffset": offset + limit if offset + limit < total else None,
        }

    def slides(self, index):
        slides = self.linked("ppt/presentation.xml", "sldId")
        if index >= len(slides):
            raise ApiError(400, "page_out_of_range", "幻灯片索引越界", count=len(slides))
        paragraphs = []
        used = 0
        for p in _nodes(self.tree(slides[index][1]), "p"):
            line = _text(p)
            if line and used < PREVIEW_CHARS:
                paragraphs.append(line[: PREVIEW_CHARS - used])
                used += len(line)
        return {"page": index, "pages": len(slides), "paragraphs": paragraphs, "truncated": used > PREVIEW_CHARS}


def sliced(values, offset, limit, key):
    end = offset + limit
    return {
        key: values[offset:end],
        "offset": offset,
        "total": len(values),
        "nextOffset": end if end < len(values) else None,
    }


def office_or_archive(path, kind, page, offset, limit):
    if path.stat().st_size > DOCUMENT_LIMIT:
        raise ApiError(413, "preview_limit", "文档超过预览上限，仍可下载")
    with zipfile.ZipFile(path) as z:
        members = z.infolist()
        if len(members) > 10000:
            raise ApiError(413, "preview_limit", "归档条目过多")
        if kind == "archive":
            return sliced(
                [
                    {
                        "name": m.filename,
                        "size": m.file_size,
                        "compressedSize": m.compress_size,
                        "directory": m.is_dir(),
                    }
                    for m in members
                ],
                offset,
                limit,
                "entries",
            )
        office = Office(z)
        if kind == "document":
            return office.document(offset, limit)
        if kind == "workbook":
            return office.workbook(page, offset, limit)
        return office.slides(page)


def pdf_page(path, index, edge=None):
    if path.stat().st_size > DOCUMENT_LIMIT:
        raise ApiError(413, "preview_limit", "PDF 超过服务器渲染上限，仍可读取原文件")
    with PDF_LOCK:
        doc = pdfium.PdfDocument(str(path))
        try:
            if index >= len(doc):
                raise ApiError(400, "page_out_of_range", "PDF 页索引越界", count=len(doc))
            page = doc[index]
            try:
                width, height = page.get_size()
                if not all(math.isfinite(v) and v > 0 for v in (width, height)):
                    raise ApiError(422, "invalid_document", "PDF 页面尺寸无效")
                if edge:
                    bitmap = page.render(scale=edge / max(width, height))
                    try:
                        return png(bitmap.to_pil())
                    finally:
                        bitmap.close()
                layer = page.get_textpage()
                try:
                    count = layer.count_chars()
                    text = layer.get_text_range(0, min(count, PREVIEW_CHARS)) if count else ""
                    return {
                        "page": index,
                        "pages": len(doc),
                        "width": width,
                        "height": height,
                        "text": text,
                        "truncated": count > PREVIEW_CHARS,
                    }
                finally:
                    layer.close()
            finally:
                page.close()
        finally:
            doc.close()


def png(im):
    out = io.BytesIO()
    im.save(out, format="PNG")
    return out.getvalue()


def image_info(path, edge=None):
    with Image.open(path) as im:
        if im.width * im.height > IMAGE_PIXELS:
            raise ApiError(413, "preview_limit", "图片像素数超过预览上限")
        if edge:
            im.thumbnail((edge, edge))
            rendered = ImageOps.exif_transpose(im)
            if rendered.mode not in ("L", "LA", "RGB", "RGBA", "P"):
                rendered = rendered.convert("RGB")
            return png(rendered)
        return {"width": im.width, "height": im.height, "format": im.format, "frames": getattr(im, "n_frames", 1)}


def text_window(value, query):
    offset = number(query.get("offset"), 0, 0, 5000000, "offset")
    start_line = value.count("\n", 0, offset) + 1
    if not offset and "line" in query:
        target = number(query.get("line"), 1, 1, 5000000, "line")
        while start_line < target:
            newline = value.find("\n", offset)
            if newline < 0:
                break
            offset = newline + 1
            start_line += 1
    piece = value[offset : offset + PREVIEW_CHARS]
    end = offset + len(piece)
    return {"text": piece, "offset": offset, "startLine": start_line, "nextOffset": end if end < len(value) else None}


def preview(path, name, query, render=False):
    kind, mime = classify(name)
    page = number(query.get("page"), 0, 0, 100000, "page")
    offset = number(query.get("offset"), 0, 0, 5000000, "offset")
    limit = number(query.get("limit"), 40, 1, 100, "limit")
    try:
        if render:
            edge = number(query.get("edge"), 768, 32, 1600, "edge")
            if kind == "pdf":
                return pdf_page(path, page, edge)
            if kind == "image":
                return image_info(path, edge)
            raise ApiError(415, "no_raster_preview", "此格式没有 PNG 渲染模式")
        if (
            kind in ("code", "text", "markdown", "table")
            or kind == "binary"
            and path.stat().st_size <= TEXT_LIMIT
        ):
            try:
                value, enc, truncated = read_text(path, query.get("encoding"))
            except ApiError as e:
                if kind == "binary" and e.code == "not_text":
                    return {"kind": "binary", "mime": mime, "downloadOnly": True}
                raise
            if kind == "table":
                dialect = "\t" if name.lower().endswith(".tsv") else ","
                reader = csv.reader(io.StringIO(value, newline=""), delimiter=dialect)
                sample = list(itertools.islice(reader, offset, offset + limit + 1))
                rows = [[cell[:512] for cell in row[:48]] for row in sample[:limit]]
                data = {
                    "rows": rows,
                    "offset": offset,
                    "nextOffset": offset + limit if len(sample) > limit else None,
                    "truncated": truncated,
                    "encoding": enc,
                }
            else:
                data = {
                    **text_window(value, query),
                    "encoding": enc,
                    "truncated": truncated,
                    "language": Path(name).suffix.lstrip(".").lower(),
                }
                if kind == "binary":
                    kind = "text"
        elif kind == "pdf":
            data = pdf_page(path, page)
        elif kind == "image":
            data = image_info(path)
        elif kind in ("document", "workbook", "slides", "archive"):
            data = office_or_archive(path, kind, page, offset, limit)
        elif kind in ("audio", "video"):
            data = {"seekable": True, "playback": "native"}
        else:
            data = {"downloadOnly": True}
        return dict(kind=kind, mime=mime, **data)
    except ApiError:
        raise
    except (Image.DecompressionBombError, OverflowError) as exc:
        raise ApiError(413, "preview_limit", "预览超过资源上限") from exc
    except (
        ValueError,
        IndexError,
        KeyError,
        OSError,
        RuntimeError,
        zipfile.BadZipFile,
        DefusedXmlException,
        xml.ParseError,
        csv.Error,
        pdfium.PdfiumError,
    ) as exc:
        raise ApiError(
            422, "invalid_document", "文件损坏、受密码保护，或与扩展名不符", fallback="download"
        ) from exc
