"""只读统计 AgentsHost 的数据库和日志，作为后端方案 B1、B5、B9 等项的验收基线。

用法：
    python -I baseline.py                                 # 读取 %LOCALAPPDATA%\\AgentsHost
    python -I baseline.py --data-dir <数据目录>
    python -I baseline.py --json --out before.json        # 存一份，便于改动后对比

数据库以只读方式打开；除了 --out 指定的文件，不写任何东西。宿主运行时也可以执行。只用标准库。
保存结果请用 --out：PowerShell 5.1 的重定向会按控制台代码页转码，中文会乱。
"""

from __future__ import annotations

import argparse
import json
import os
import sqlite3
import sys
from pathlib import Path


def scalar(con, sql, args=()):
    try:
        row = con.execute(sql, args).fetchone()
    except sqlite3.Error:
        return None
    return row[0] if row else None


def rows(con, sql):
    try:
        return con.execute(sql).fetchall()
    except sqlite3.Error:
        return []


def collect(root: Path) -> dict:
    db = root / "rooms.sqlite3"
    if not db.is_file():
        raise SystemExit(f"找不到数据库：{db}")
    con = sqlite3.connect(f"{db.resolve().as_uri()}?mode=ro", uri=True)
    try:
        tables = {r[0] for r in rows(con, "SELECT name FROM sqlite_master WHERE type='table'")}
        data = {"dataDir": str(root), "schemaVersion": scalar(con, "PRAGMA user_version")}
        data["messages"] = scalar(con, "SELECT count(*) FROM host_messages") or 0
        data["turns"] = scalar(con, "SELECT count(*) FROM host_work") or 0
        data["turnStates"] = dict(rows(con, "SELECT state, count(*) FROM host_work GROUP BY state"))
        # B11 之后审批可能迁到类型化表 approvals。
        if "approvals" in tables:
            data["approvals"] = scalar(con, "SELECT count(*) FROM approvals") or 0
        else:
            data["approvals"] = scalar(con, "SELECT count(*) FROM host_objects WHERE kind='approval'") or 0
        by_type = rows(
            con,
            "SELECT type, count(*), coalesce(sum(length(CAST(data_json AS BLOB))), 0) "
            "FROM events GROUP BY type ORDER BY 3 DESC",
        )
        data["events"] = {
            "count": sum(n for _, n, _ in by_type),
            "bytes": sum(b for _, _, b in by_type),
            "byType": [{"type": t, "count": n, "bytes": b} for t, n, b in by_type],
        }
        data["messageEvents"] = sum(n for t, n, _ in by_type if t.startswith("message."))
        data["search"] = {
            "dirty": scalar(con, "SELECT count(*) FROM search_dirty"),
            "indexed": scalar(con, "SELECT count(*) FROM search_docs"),
        }
        data["process"] = {
            name: scalar(con, f"SELECT count(*) FROM {name}")
            for name in ("process_runs", "process_steps", "process_chunks")
            if name in tables
        }
    finally:
        con.close()
    data["files"] = {
        p.name: p.stat().st_size for p in (db, root / "rooms.sqlite3-wal") if p.is_file()
    }
    log = root / "host.log"
    if log.is_file():
        text = log.read_text(encoding="utf-8", errors="replace")
        data["hostLog"] = {
            "lines": text.count("\n"),
            "tracebacks": text.count("Traceback (most recent call last)"),
            "neverRetrieved": text.count("exception was never retrieved"),
        }
    return data


def size(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024


def report(d):
    out = [f"AgentsHost 基线 · {d['dataDir']}", f"  schema user_version：{d['schemaVersion']}"]
    states = "，".join(f"{k} {v}" for k, v in sorted(d["turnStates"].items()))
    out.append(f"  消息 {d['messages']:,} 条 · 回合 {d['turns']:,} 个（{states or '无'}）")
    per_turn = d["approvals"] / d["turns"] if d["turns"] else 0
    out.append(f"  审批 {d['approvals']:,} 次 · 平均每回合 {per_turn:.2f} 次")
    ev = d["events"]
    per_msg = d["messageEvents"] / d["messages"] if d["messages"] else 0
    out.append(
        f"  事件 {ev['count']:,} 条 · {size(ev['bytes'])} · 每条消息平均 {per_msg:.1f} 条 message.* 事件"
    )
    for item in ev["byType"][:12]:
        avg = item["bytes"] / item["count"] if item["count"] else 0
        out.append(
            f"    {item['type']:<28} {item['count']:>7,} 条 {size(item['bytes']):>10}  平均 {size(avg)}"
        )
    s = d["search"]
    out.append(f"  搜索索引：待处理 {s['dirty']} · 已索引 {s['indexed']}")
    if d["process"]:
        out.append("  过程：" + " · ".join(f"{k} {v:,}" for k, v in d["process"].items()))
    out.append("  文件：" + " · ".join(f"{k} {size(v)}" for k, v in d["files"].items()))
    if "hostLog" in d:
        h = d["hostLog"]
        out.append(
            f"  host.log：{h['lines']} 行 · Traceback {h['tracebacks']} 处 · 未取回的任务异常 {h['neverRetrieved']} 处"
        )
    return "\n".join(out)


def main():
    default = Path(os.environ.get("LOCALAPPDATA", ".")) / "AgentsHost"
    parser = argparse.ArgumentParser(description="AgentsHost 只读基线统计")
    parser.add_argument("--data-dir", type=Path, default=default, help="宿主数据目录")
    parser.add_argument("--json", action="store_true", help="输出 JSON")
    parser.add_argument("--out", type=Path, help="把结果按 UTF-8 写入该文件")
    args = parser.parse_args()
    data = collect(args.data_dir)
    text = json.dumps(data, ensure_ascii=False, indent=2) if args.json else report(data)
    if args.out:
        args.out.write_text(text + "\n", encoding="utf-8")
        return
    if not sys.stdout.isatty():
        # 管道输出时 Windows 默认用 ANSI 代码页，改成 UTF-8。
        sys.stdout.reconfigure(encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
