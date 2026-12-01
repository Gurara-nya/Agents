"""Manual seats: a roundtable seat with no model behind it.

When a turn reaches the seat, the host renders the delivery and its prior context as one complete
Markdown brief. The user copies it to any outside assistant and pastes the reply back. The reply is
published as the seat's answer; an explicit handoff in it is delivered afterwards through the same
path as `send_message`, so depth limits and mode rules still apply. No process is started.
"""

from __future__ import annotations

import asyncio
import json
import re
import uuid

from .models import utc_now_iso
from .native_progress import progress

VENDOR = "manual"
MODEL = "manual"
STEP = "manual-reply"

# Order and headings of the brief. Segments not listed here are left out of the Markdown.
SECTIONS = [
    ("roleInstructions", "你的角色"),
    ("request", "本次交给你的内容"),
    ("call", "成员之间的往来"),
    ("quote", "被引用的原文"),
    ("handoff", "接力 / 讨论进度"),
    ("debate", "讨论简报"),
    ("workItem", "工作项"),
    ("approvedPlan", "已批准的计划"),
    ("review", "审阅目标"),
    ("board", "看板目标"),
    ("memory", "圆桌记忆"),
    ("attachments", "附件（只有元数据，内容请到工作台查看）"),
    ("forkSource", "分叉来源摘要"),
    ("compressed", "更早的讨论（已压缩）"),
    ("publicMessages", "圆桌最近的公开发言（按时间顺序）"),
]
MODES = {
    "relay": "接力",
    "discuss": "讨论",
    "board": "看板派单",
    "direct": "点名",
    "broadcast": "全群",
    "fanout": "各自作答",
}
DELIVERY_NOTE = (
    "人工席位：宿主把本轮输入整理成 Markdown，由用户复制给外部助手，再把回复粘贴回圆桌。"
    "外部助手不能调用圆桌工具；需要交给其他成员，或找 TA 交流、质疑、求助时，在回复末尾写交付块。"
)

_FENCE = re.compile(r"```[ \t]*handoff[^\n]*\n(.*?)```[ \t]*", re.S | re.I)
_DIRECTIVE = re.compile(
    r"^\s*(?:[*_>#\-]+\s*)?(?:交付给|交给|交付|转交给|转交|移交给|移交|handoff(?:\s+to)?|hand\s+off\s+to|deliver\s+to)"
    r"\s*[*_]*\s*[:：]\s*[*_]*\s*(.+?)\s*$",
    re.I,
)
_TO = re.compile(r"^\s*(?:to|收件人|交给|交付|成员)\s*[:：]\s*(.*)$", re.I)
_INTENT = re.compile(r"^\s*(?:intent|意图|类型|方式)\s*[:：]\s*(.*)$", re.I)
_NOTE = re.compile(r"^\s*(?:note|说明|备注|任务|内容)\s*[:：]\s*(.*)$", re.I)
_NOTE_SPLIT = re.compile(r"\s*(?:[，,;；]\s*)?(?:说明|备注|note)\s*[:：]\s*", re.I)
_MENTION = re.compile(r"(?<![\w@])@([\w一-鿿][\w.\-一-鿿]{0,47})")
_USER = {"user", "用户", "我"}


class _Seat:
    """No process runs for a manual seat. This stands in for one so the fleet treats it as live."""

    def __init__(self):
        self.returncode = None
        self.pid = None


class ManualSeat:
    def __init__(self, cwd, url=None, token=None):
        self.cwd, self.url, self.token = cwd, url, token
        self.proc = _Seat()
        self.sid = None
        self.model = MODEL
        self.settings = {}
        self.applied = None
        self.reply = None
        self.handoff = None
        # 开始等待粘贴的时间（UTC ISO），用于“待你处理”排序；不在等待时为 None。
        self.since = None

    @property
    def waiting(self):
        return self.reply is not None and not self.reply.done()

    async def start(self):
        return None

    async def setup(self, sid, model, writable):
        self.model = model or MODEL
        self.sid = sid or "manual-" + uuid.uuid4().hex
        self.applied = {"model": MODEL, "accessMode": "read-only", "accessEvidence": "manualSeat"}
        return self.sid

    async def run(self, text, update, approve):
        self.handoff = None
        self.reply = asyncio.get_running_loop().create_future()
        self.since = utc_now_iso()
        await update("started", self.sid)
        await update("manual", {"characters": len(text)})
        try:
            body, handoff = await self.reply
        finally:
            self.reply = None
            self.since = None
        self.handoff = handoff
        await update(
            "process",
            progress(
                "run",
                "manual",
                STEP,
                "已收到你粘贴的回复",
                "done",
                attributes={"characters": len(body), "handoff": bool(handoff)},
            ),
        )
        return body

    def submit(self, body, handoff):
        if not self.waiting:
            return False
        self.reply.set_result((body, handoff))
        return True

    async def cancel(self):
        if self.waiting:
            self.reply.set_exception(InterruptedError("回合已取消"))

    async def native_directory(self, sid):
        return None

    async def history(self, sid):
        return []

    async def close(self):
        await self.cancel()
        self.proc.returncode = 0


def _json(text):
    try:
        return json.loads(text)
    except (TypeError, ValueError):
        return None


def _lines(pairs):
    return "\n".join(f"- {label}：{value}" for label, value in pairs if isinstance(value, str) and value.strip())


def _section(kind, text):
    data = _json(text) if kind in ("roleInstructions", "handoff", "board") else None
    if kind == "roleInstructions" and isinstance(data, dict):
        return _lines(
            [("名称", data.get("name")), ("职责", data.get("description")), ("每轮要求", data.get("instructions"))]
        )
    if kind == "handoff" and isinstance(data, dict):
        mode = MODES.get(data.get("mode"), data.get("mode"))
        return _lines(
            [
                ("模式", mode if isinstance(mode, str) else None),
                ("目标", data.get("goal")),
                ("进度", f"第 {data.get('turn')} 次交接，上限 {data.get('limit')}" if data.get("turn") else None),
                ("上一位的结论", data.get("conclusion")),
            ]
        )
    if kind == "board" and isinstance(data, dict):
        return _lines([("目标", data.get("goal"))])
    if kind == "debate":
        return untool(text)
    if kind in ("workItem", "approvedPlan", "review", "attachments"):
        parsed = _json(text)
        pretty = json.dumps(parsed, ensure_ascii=False, indent=2) if parsed is not None else text
        return "```json\n" + pretty + "\n```"
    return text


def untool(text):
    """讨论简报是写给能调用工具的成员的；人工席位改成在回复末尾写结构化块。"""
    text = re.sub(r"(?:调用|用)\s*一次\s*debate_(\w+)", lambda m: f"写一个 {m[1]} 块", text)
    text = re.sub(r"调用\s*debate_(\w+)\s*", lambda m: f"在回复末尾写 {m[1]} 块", text)
    text = re.sub(r"debate_(\w+)", lambda m: f"{m[1]} 块", text)
    return (
        text.replace("readyToConverge", "ready")
        .replace("可用 get_message 查原文", "原文见下方公开发言")
        .replace("用上面的工具提交", "按“回复要求”写成结构化块")
    )


# 讨论各阶段要求的结构化块（与 debate_* 工具的参数一一对应）。
PHASE_BLOCKS = {
    "position": (
        "立论：在回复最后附上一个立场块。",
        [
            "```position",
            "stance: 你的立场（一句话）",
            "arguments: 论据一; 论据二",
            "assumptions: 关键假设一; 关键假设二",
            "confidence: 0.7",
            "wouldChangeMind: 什么证据会让你改主意",
            "```",
        ],
    ),
    "challenge": (
        "质询：每条质询写一个 challenge 块（最多 3 个）；继续追问自己提过的争点时写 issue: 争点编号，省略 target 和 claim。"
        "看法变了时再附一个 position 块，可加 ready: yes 表示可以收敛。",
        [
            "```challenge",
            "target: 被质询成员的名字或 ID",
            "claim: 被质询的原话或论点",
            "objection: 为什么不成立",
            "evidence: 证据（可省略）",
            "severity: major（会推翻结论写 blocking，小问题写 minor）",
            "```",
        ],
    ),
    "rebuttal": (
        "答辩：每条指向你的未决争点写一个 answer 块；outcome 写 concede（让步）、defend（坚持，需要新的论据或证据）"
        "或 refine（修正立场）。最后附一个 position 块更新立场，可加 ready: yes。",
        [
            "```answer",
            "issue: 争点编号，例如 iss_1",
            "outcome: defend",
            "explanation: 你的回应",
            "evidence: 证据（可省略）",
            "```",
        ],
    ),
    "verdict": (
        "裁决：你是主持人，在回复最后附上一个裁决块；需要用户拍板时写 needsUser: yes。",
        [
            "```verdict",
            "recommendation: 推荐结论",
            "rationale: 依据",
            "consensus: 共识一; 共识二",
            "dissent: 成员名: 该方最强论据; 成员名: 该方最强论据",
            "openQuestions: 未决问题一; 未决问题二",
            "confidence: 0.8",
            "needsUser: no",
            "```",
        ],
    ),
}


def render(room_name, member, sections, roster, *, debating=False, phase=None, handoff=None):
    """The complete Markdown brief for one manual turn.

    `roster` lists {"id", "name", "description", "aliases"} for everyone on the table. `phase` is the
    debate phase of this turn, if any. `handoff` is None when the reply may name the next member,
    otherwise the reason it can't (relay / debate order, answer-only mode).
    """
    by_kind = {}
    for seg in sections:
        by_kind.setdefault(seg.kind, []).append(seg.text)
    out = [
        f"# {room_name} · 交给「{member['name']}」",
        "",
        "> 这份输入由 Agents 圆桌整理。请把全文复制给你使用的任意 AI 助手，拿到回复后，把回复完整粘贴回圆桌。",
    ]
    for kind, title in SECTIONS:
        for text in by_kind.get(kind, []):
            body = _section(kind, text).strip()
            if body:
                out += ["", f"## {title}", "", body]
    out += [
        "",
        "## 回复要求",
        "",
        "请以上面“你的角色”的身份，直接用 Markdown 写出你这一轮的回复。回复会原样发布到圆桌，"
        "末尾的结构化块会被圆桌读取并整理成易读的文字。",
    ]
    if debating and phase in PHASE_BLOCKS:
        note, block = PHASE_BLOCKS[phase]
        out += ["", note, "", *block]
    if handoff is None and not debating:
        out += [
            "",
            "如果需要请圆桌里的其他成员接着做，或者找 TA 交流、质疑（反驳）、求助，请在回复最后附上一个交付块；"
            "不需要就不要写。质疑和求助时，对方的回复会交回给你（轮到你时再转交一次）：",
            "",
            "```handoff",
            "to: 成员名或 ID，多个用逗号分隔",
            "intent: 交流 / 质疑 / 求助（可省略，默认交流）",
            "note: 交给他们时的说明",
            "```",
        ]
    elif handoff:
        out += ["", f"不需要写交付块：{handoff}。"]
    others = [m for m in roster if m["id"] != member["id"]]
    if others:
        out += ["", "圆桌成员：" if handoff or debating else "可以交付的成员："]
        for m in others:
            extra = "；".join(
                v
                for v in (
                    (m.get("description") or "").strip()[:120],
                    "也叫 " + "、".join(m["aliases"][:4]) if m.get("aliases") else "",
                )
                if v
            )
            out.append(f"- {m['name']}（{m['id']}）" + (f"：{extra}" if extra else ""))
    if handoff is None and not debating:
        out.append("- 用户（user）：把结论交回给用户")
    return "\n".join(out) + "\n"


_TASK_DROP = re.compile(r"task_report|ask_conductor|^\s*交流：|^\s*超出后")


def with_task(markdown, envelope, kind):
    """指挥者派给人工席位的任务：派单写成独立一节，回复要求改为附任务报告块。"""
    lines = [ln for ln in envelope.strip().splitlines() if ln.strip() and not _TASK_DROP.search(ln)]
    section = ["## 指挥者派给你的任务", "", *lines, "", "权限：只读。人工席位不能修改文件、运行命令或调用工具。"]
    report = [
        "## 回复要求",
        "",
        "请以“你的角色”的身份完成上面的任务，直接用 Markdown 写出结果。回复会发布到圆桌，并作为任务结果交给指挥者。",
        "",
        "请在回复最后附上任务报告块，指挥者据此决定下一步：",
        "",
        "```report",
        "status: done",
        "summary: 一句话结论（写结论，不写过程）",
        "risks: 风险一; 风险二",
        "needs: 需要谁做什么",
    ]
    if kind == "review":
        report.append("approved: yes")
    if kind == "test":
        report += ["failures: 0", "total: 0"]
    report += [
        "```",
        "",
        "status 写 done（完成）、blocked（受阻，写清卡在哪里、需要谁做什么）、failed（失败）或 progress（只是阶段进展）。"
        + ("审阅任务用 approved 表示设计是否还需要改。" if kind == "review" else "")
        + ("测试任务填写 failures 和 total。" if kind == "test" else ""),
        "不需要写交付块：下一步由指挥者安排。",
    ]
    head, sep, rest = markdown.partition("\n## ")
    body = sep.lstrip("\n") + rest if sep else ""
    cut = body.find("## 回复要求")
    if cut >= 0:
        body = body[:cut].rstrip()
    out = head.rstrip() + "\n\n" + "\n".join(section)
    if body:
        out += "\n\n" + body
    return out + "\n\n" + "\n".join(report) + "\n"


def _names(text):
    names = (t.strip(" @*_`") for t in re.split(r"[\s,，、;；/]+", text or ""))
    return [n for n in names if n]


# --------------------------------------------------------------------------- structured blocks

_STRUCTURED = re.compile(r"```[ \t]*(report|position|challenge|answer|verdict)\b[^\n]*\n(.*?)```[ \t]*", re.S | re.I)
_FIELD = re.compile(r"^\s*(?:[-*•]\s*)?([A-Za-z一-鿿]+)\s*[:：]\s*(.*)$")
_KEYS = {
    "report": {
        "status": ("status", "状态"),
        "summary": ("summary", "结论", "总结", "摘要"),
        "risks": ("risks", "risk", "风险"),
        "needs": ("needs", "need", "需要", "需求"),
        "artifacts": ("artifacts", "artifact", "产物"),
        "approved": ("approved", "通过", "审阅通过"),
        "failures": ("failures", "失败数", "失败"),
        "total": ("total", "总数", "用例数"),
    },
    "position": {
        "stance": ("stance", "立场"),
        "arguments": ("arguments", "论据"),
        "assumptions": ("assumptions", "假设"),
        "confidence": ("confidence", "置信度"),
        "wouldChangeMind": ("wouldchangemind", "改变主意", "改主意"),
        "readyToConverge": ("ready", "readytoconverge", "可以收敛", "收敛"),
    },
    "challenge": {
        "target": ("target", "对象", "质询对象"),
        "claim": ("claim", "论点"),
        "objection": ("objection", "反驳", "质疑"),
        "evidence": ("evidence", "证据"),
        "severity": ("severity", "严重度", "级别"),
        "issueId": ("issue", "issueid", "争点"),
    },
    "answer": {
        "issueId": ("issue", "issueid", "争点"),
        "outcome": ("outcome", "结果", "处理"),
        "explanation": ("explanation", "说明", "回应"),
        "evidence": ("evidence", "证据"),
    },
    "verdict": {
        "recommendation": ("recommendation", "推荐结论", "结论", "推荐"),
        "rationale": ("rationale", "依据", "理由"),
        "consensus": ("consensus", "共识"),
        "dissent": ("dissent", "分歧", "保留分歧"),
        "openQuestions": ("openquestions", "未决问题", "未决"),
        "confidence": ("confidence", "置信度"),
        "needsUser": ("needsuser", "需要用户", "需要你决定", "拍板"),
    },
}
_LISTS = {"risks", "needs", "artifacts", "arguments", "assumptions", "consensus", "dissent", "openQuestions"}
STATUSES = {
    "done": "done", "完成": "done", "已完成": "done",
    "blocked": "blocked", "受阻": "blocked", "阻塞": "blocked",
    "failed": "failed", "失败": "failed",
    "progress": "progress", "进行中": "progress", "进展": "progress",
}  # fmt: skip
SEVERITIES = {
    "blocking": "blocking", "阻塞": "blocking", "阻断": "blocking",
    "major": "major", "重要": "major", "主要": "major",
    "minor": "minor", "次要": "minor", "轻微": "minor",
}  # fmt: skip
OUTCOMES = {
    "concede": "concede", "让步": "concede", "接受": "concede",
    "defend": "defend", "坚持": "defend", "辩护": "defend",
    "refine": "refine", "修正": "refine", "调整": "refine",
}  # fmt: skip
_YES = {"yes", "y", "true", "1", "是", "对", "需要", "可以", "通过"}
_NO = {"no", "n", "false", "0", "否", "不", "不需要", "不可以", "不通过", "不用"}
SEVERITY_LABEL = {"blocking": "阻塞", "major": "重要", "minor": "次要"}
OUTCOME_LABEL = {"concede": "让步", "defend": "坚持", "refine": "修正"}
REPORT_LABEL = {"done": "完成", "blocked": "受阻", "failed": "失败", "progress": "进行中"}


def _fields(kind, body):
    aliases = {a.casefold(): key for key, names in _KEYS[kind].items() for a in names}
    out, key = {}, None
    for raw in body.splitlines():
        m = _FIELD.match(raw)
        if m and m[1].casefold() in aliases:
            key = aliases[m[1].casefold()]
            out.setdefault(key, [])
            if m[2].strip():
                out[key].append(m[2].strip())
        elif key and raw.strip():
            out[key].append(re.sub(r"^\s*[-*•]\s*", "", raw).strip())
    return out


def _word(values):
    """First token of an enum-like value: "done（完成）" → "done"."""
    text = " ".join(values).strip().strip("`*_")
    return re.split(r"[\s（(|/，,。；;]", text, maxsplit=1)[0].casefold() if text else ""


def _flag(values):
    word = _word(values)
    return True if word in _YES else False if word in _NO else None


def _number(values, *, ratio=False):
    text = " ".join(values).strip()
    m = re.search(r"-?\d+(?:\.\d+)?", text)
    if not m:
        return None
    value = float(m[0])
    if ratio:
        if "%" in text or value > 1:
            value /= 100
        return round(min(max(value, 0.0), 1.0), 3)
    return int(value)


def _items(values):
    out = []
    for v in values:
        out += [p.strip() for p in re.split(r"[;；]", v)]
    return [v for v in out if v][:12]


def _normalize(kind, fields, roster):
    text = lambda key: "\n".join(v for v in fields.get(key, []) if v).strip()  # noqa: E731
    item = {}
    for key in _KEYS[kind]:
        if key in _LISTS:
            item[key] = _items(fields.get(key, []))
        elif key == "confidence":
            item[key] = _number(fields.get(key, []), ratio=True)
        elif key in ("failures", "total"):
            item[key] = _number(fields.get(key, [])) if key in fields else None
        elif key in ("approved", "readyToConverge", "needsUser"):
            item[key] = _flag(fields.get(key, [])) if key in fields else None
        elif key in ("status", "severity", "outcome"):
            table = {"status": STATUSES, "severity": SEVERITIES, "outcome": OUTCOMES}[key]
            raw = text(key)
            item[key] = table.get(_word(fields.get(key, []))) if raw else None
            if raw and item[key] is None:
                item[key + "Raw"] = raw
        else:
            item[key] = text(key)
    if kind == "challenge":
        names = _names(item["target"])
        item["targetId"] = (resolve(names[:1], roster)[0] or [None])[0] if names and roster is not None else None
    if kind == "verdict":
        dissent = []
        for entry in item["dissent"]:
            who, why = ("", entry)
            if m := re.match(r"^\s*([^:：]{1,40})[:：]\s*(.+)$", entry):
                who, why = m[1], m[2]
            dissent.append({"member": who.strip(), "argument": why.strip()})
        item["dissent"] = dissent
    if kind in ("challenge", "answer") and item.get("issueId"):
        item["issueId"] = item["issueId"].strip("` ")
    return item


def _readable(kind, item, names):
    """把结构化块换成发布到圆桌的易读文字。"""
    if kind == "position":
        conf = "" if item["confidence"] is None else f"（置信度 {item['confidence']:.2f}）"
        out = [f"**立场**{conf}：{item['stance'] or '（未写）'}"]
        if item["arguments"]:
            out.append("- 论据：" + "；".join(item["arguments"]))
        if item["assumptions"]:
            out.append("- 假设：" + "；".join(item["assumptions"]))
        if item["wouldChangeMind"]:
            out.append("- 什么会让我改主意：" + item["wouldChangeMind"])
        if item["readyToConverge"] is not None:
            out.append("- " + ("可以收敛" if item["readyToConverge"] else "还不能收敛"))
        return "\n".join(out)
    if kind == "challenge":
        sev = SEVERITY_LABEL.get(item["severity"] or "major", "重要")
        if item["issueId"] and not item["target"]:
            head = f"**继续追问 {item['issueId']}**（{sev}）：{item['objection']}"
        else:
            who = names.get(item["targetId"], item["target"] or "?")
            claim = f"“{item['claim']}”——" if item["claim"] else ""
            head = f"**质询 → {who}**（{sev}）：{claim}{item['objection']}"
        return head + (f"\n- 证据：{item['evidence']}" if item["evidence"] else "")
    if kind == "answer":
        outcome = OUTCOME_LABEL.get(item["outcome"], item.get("outcomeRaw") or "?")
        head = f"**答辩 {item['issueId'] or '?'}**（{outcome}）：{item['explanation']}"
        return head + (f"\n- 证据：{item['evidence']}" if item["evidence"] else "")
    if kind == "verdict":
        out = [f"**裁决**：{item['recommendation'] or '（未写）'}"]
        if item["rationale"]:
            out.append("- 依据：" + item["rationale"])
        out += ["- 共识：" + c for c in item["consensus"]]
        out += [f"- 保留分歧（{d['member'] or '?'}）：{d['argument']}" for d in item["dissent"]]
        out += ["- 未决：" + q for q in item["openQuestions"]]
        if item["needsUser"]:
            out.append("- 需要你拍板")
        return "\n".join(out)
    return ""


def parse(text, roster=None):
    """Everything the host reads from a pasted reply.

    Returns {"body", "handoff", "report", "position", "challenges", "answers", "verdict"}. Structured
    blocks (report / position / challenge / answer / verdict) are taken out of the body; debate blocks
    are replaced with a readable summary, the task report is dropped (the run card shows it).
    """
    names = {m["id"]: m["name"] for m in roster or []}
    found = {"report": None, "position": None, "challenges": [], "answers": [], "verdict": None}

    def take(m):
        kind = m[1].lower()
        item = _normalize(kind, _fields(kind, m[2]), roster)
        if kind in ("report", "position", "verdict"):
            found[kind] = item
        else:
            found[kind + "s"].append(item)
        return "" if kind == "report" else "\n" + _readable(kind, item, names) + "\n"

    body = _STRUCTURED.sub(take, (text or "").replace("\r\n", "\n").replace("\r", "\n"))
    body, handoff = parse_reply(re.sub(r"\n{3,}", "\n\n", body).strip(), roster)
    return {"body": body, "handoff": handoff, **found}


def first_paragraph(text, limit=600):
    """任务报告的默认结论：正文第一段（去掉标题符号），过长截断。"""
    for block in re.split(r"\n\s*\n", text or ""):
        line = re.sub(r"^[#>\s*-]+", "", block.strip()).strip()
        if line:
            return line if len(line) <= limit else line[: limit - 1] + "…"
    return ""


def parse_reply(text, roster=None):
    """Split a pasted reply into (published body, handoff request or None).

    A ```handoff block wins over a trailing "交付：@成员" line. A trailing line only counts when at
    least one of its names is on the table (given `roster`), so an ordinary closing sentence is never
    cut from the reply. Plain @mentions in the body are not handoffs; `mentions()` reports them.
    """
    body = (text or "").replace("\r\n", "\n").replace("\r", "\n")
    blocks = list(_FENCE.finditer(body))
    if blocks:
        from .member_calls import intent_of

        block = blocks[-1]
        names, note, intent, raw = [], [], None, None
        for line in block.group(1).splitlines():
            if m := _TO.match(line):
                names += _names(m.group(1))
            elif not note and (m := _INTENT.match(line)):
                # “交流 / 质疑 / 求助（可省略，默认交流）”原样抄回来时取第一个说法。
                raw = m.group(1).strip()
                words = re.split(r"[\s/|,，、（(]+", raw)
                intent = next((v for v in map(intent_of, words) if v), None)
            elif m := _NOTE.match(line):
                note.append(m.group(1))
            elif note and line.strip():
                note.append(line.strip())
        body = re.sub(r"\n{3,}", "\n\n", body[: block.start()] + body[block.end() :]).strip()
        request = {"names": names, "note": "\n".join(note).strip(), "source": "block"}
        if intent:
            request["intent"] = intent
        elif raw:
            request["intentRaw"] = raw[:80]
        return body, request
    lines = body.rstrip().split("\n")
    last = next((i for i in range(len(lines) - 1, -1, -1) if lines[i].strip()), None)
    if last is not None and (m := _DIRECTIVE.match(lines[last])):
        parts = _NOTE_SPLIT.split(m.group(1), maxsplit=1)
        target, note = parts[0], parts[1] if len(parts) > 1 else ""
        if not note:
            cut = min((i for i in (target.find("："), target.find(":")) if i >= 0), default=-1)
            if cut >= 0:
                target, note = target[:cut], target[cut + 1 :]
        names = _names(target)
        if names and (roster is None or resolve(names, roster)[0]):
            return "\n".join(lines[:last]).strip(), {"names": names, "note": note.strip(), "source": "line"}
    return body.strip(), None


def _fold(value):
    return re.sub(r"[\s@]", "", str(value)).casefold()


def resolve(names, roster):
    """Map free-form names to member ids. Returns (ids, unknown names); "user" stays "user"."""
    lookup = {}
    for m in roster:
        for key in (m["id"], m["name"], *(m.get("aliases") or [])):
            lookup.setdefault(_fold(key), m["id"])
    ids, unknown = [], []
    for name in names:
        folded = _fold(name)
        mid = "user" if folded in _USER else lookup.get(folded)
        if mid is None:
            unknown.append(name)
        elif mid not in ids:
            ids.append(mid)
    return ids, unknown


def mentions(body, roster):
    stripped = re.sub(r"```.*?```", "", body or "", flags=re.S)
    return resolve(_MENTION.findall(stripped), roster)[0]
