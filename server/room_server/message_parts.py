"""Structured, non-executable presentation of public message text."""

import hashlib
import json
import re
from urllib.parse import unquote, urlsplit

from markdown_it import MarkdownIt
from markdown_it.tree import SyntaxTreeNode

from .file_store import number

PARSER = MarkdownIt("commonmark", {"html": False, "maxNesting": 32}).enable(["table", "strikethrough"])
MENTION = re.compile(r"(?<![\w@])@([a-zA-Z0-9][a-zA-Z0-9_-]{0,63})(?![\w-])")
KINDS = {
    "bullet_list": "list",
    "ordered_list": "list",
    "list_item": "listItem",
    "blockquote": "quote",
    "strong": "strong",
    "em": "emphasis",
    "s": "strikethrough",
    "th": "cell",
    "td": "cell",
    "tr": "row",
    "thead": "tableHead",
    "tbody": "tableBody",
    "code_inline": "inlineCode",
    "hr": "divider",
    "softbreak": "softBreak",
    "hardbreak": "hardBreak",
    "fence": "code",
    "code_block": "code",
}


def link_target(value):
    url = str(value or "")
    decoded = unquote(url)
    if (
        not url
        or any(ord(c) < 32 or ord(c) == 127 for c in decoded)
        or "\\" in decoded
        or decoded.startswith("//")
    ):
        return None
    try:
        parts = urlsplit(decoded)
    except ValueError:
        return None
    if parts.scheme in ("https", "http") and parts.hostname and not parts.username and not parts.password:
        return {"type": "web", "url": url}
    if parts.scheme == "mailto":
        return {"type": "email", "url": url}
    if parts.scheme or parts.netloc or parts.path.startswith("/") or ".." in parts.path.split("/"):
        return None
    return {"type": "anchor" if decoded.startswith("#") else "relative", "url": url}


def parse_message(msg, members, query):
    source = msg["body"]
    tree = SyntaxTreeNode(PARSER.parse(source))
    starts = [0]
    starts.extend(m.end() for m in re.finditer(r"\r\n?|\n", source))
    if starts[-1] != len(source):
        starts.append(len(source))

    def nodes(node, mentions=True):
        typ = node.type
        children = node.children or []
        if typ == "text":
            value = node.content
            if not mentions:
                return [{"kind": "text", "text": value}]
            out = []
            end = 0
            for m in MENTION.finditer(value):
                if m[1] not in members:
                    continue
                if m.start() > end:
                    out.append({"kind": "text", "text": value[end : m.start()]})
                out.append({"kind": "mention", "text": m[0], "memberId": m[1]})
                end = m.end()
            if end < len(value):
                out.append({"kind": "text", "text": value[end:]})
            return out
        if typ == "inline":
            return [part for child in children for part in nodes(child, mentions)]
        item = {"kind": KINDS.get(typ, typ)}
        if typ in ("fence", "code_block", "code_inline"):
            item["text"] = node.content
            if typ == "fence":
                lang = (node.info.strip().split() or [""])[0][:64]
                item.update(language=lang, defaultCollapsed=len(node.content.splitlines()) > 12)
                if lang.casefold() in ("diff", "patch"):
                    item["kind"] = "diff"
            return [item]
        if typ in ("link", "image"):
            target = link_target(node.attrs.get("href" if typ == "link" else "src"))
            item["target"] = target
            if typ == "image":
                item["alt"] = node.content
        if typ == "heading":
            item["level"] = int(node.tag[1])
        if typ in ("ordered_list", "bullet_list"):
            item["ordered"] = typ == "ordered_list"
            if item["ordered"]:
                item["startNumber"] = int(node.attrs.get("start", 1))
        if typ in ("td", "th"):
            item["header"] = typ == "th"
        if children:
            item["children"] = [
                part
                for child in children
                for part in nodes(child, mentions and typ not in ("blockquote", "image", "link"))
            ]
        if typ == "list_item" and children:
            first = next((p for p in item.get("children", []) if p["kind"] == "paragraph"), {})
            texts = first.get("children", [])
            if (
                texts
                and texts[0]["kind"] == "text"
                and (m := re.match(r"^\[([ xX])\]\s+", texts[0]["text"]))
            ):
                item["kind"] = "taskItem"
                item["checked"] = m[1].lower() == "x"
                texts[0]["text"] = texts[0]["text"][m.end() :]
        if typ == "blockquote":
            item["defaultCollapsed"] = False
        return [item]

    offset = number(query.get("offset"), 0, 0, 5000000, "offset")
    limit = number(query.get("limit"), 40, 1, 100, "limit")
    items = []
    for i, node in enumerate(tree.children[offset : offset + limit], offset):
        block = nodes(node)[0]
        start, end = node.map or (0, 0)
        block.update(
            id=f"b{i}",
            lineStart=start + 1,
            lineEnd=end,
            start=starts[min(start, len(starts) - 1)],
            end=starts[min(end, len(starts) - 1)],
        )
        items.append(block)
    version = hashlib.sha256(
        json.dumps(
            [source, msg.get("state"), msg.get("attachmentIds"), msg.get("processRef"), sorted(members)],
            ensure_ascii=False,
        ).encode()
    ).hexdigest()
    total = len(tree.children)
    return {
        "formatVersion": 1,
        "roomId": msg["roomId"],
        "messageId": msg["id"],
        "state": msg.get("state"),
        "etag": '"' + version + '"',
        "offset": offset,
        "total": total,
        "nextOffset": offset + len(items) if offset + len(items) < total else None,
        "items": items,
        "attachmentIds": msg.get("attachmentIds", []),
        "processRef": msg.get("processRef"),
    }
