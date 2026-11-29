"""User-input reverse RPCs, owned by the originating seat and native turn."""

import asyncio
from urllib.parse import urlsplit

from .file_store import ApiError
from .models import utc_now_iso
from .storage import new_id
from .tool_activity import clean


class Questions:
    def __init__(self, scheduler):
        self.q = scheduler
        self.s = scheduler.s
        self.pending = {}

    def normalize(self, method, p):
        if method == "item/tool/requestUserInput":
            items = []
            for r in (p.get("questions") or [])[:32]:
                if not isinstance(r, dict) or not isinstance(r.get("id"), str) or not r["id"]:
                    raise ValueError("无效的原生提问")
                choices = [
                    {"label": clean(x["label"])[:500], "description": clean(x.get("description", ""))[:1000]}
                    for x in (r.get("options") or [])[:100]
                    if isinstance(x, dict) and isinstance(x.get("label"), str)
                ]
                items.append(
                    {
                        "id": r["id"],
                        "question": clean(r.get("question", ""))[:4000],
                        "header": clean(r.get("header", ""))[:160],
                        "options": choices,
                        "isOther": bool(r.get("isOther")),
                        "isSecret": bool(r.get("isSecret")),
                        "required": True,
                        "type": "string",
                    }
                )
            return items
        if p.get("mode") == "url":
            parsed = urlsplit(str(p.get("url", "")))
            if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
                raise ValueError("不支持的提问链接")
            return [
                {
                    "id": "confirm",
                    "question": clean(p.get("message", ""))[:4000],
                    "type": "boolean",
                    "required": True,
                    "url": p["url"],
                }
            ]
        schema = p.get("requestedSchema") or p.get("requested_schema") or {}
        props = schema.get("properties", {})
        if schema.get("type", "object") != "object" or not isinstance(props, dict) or len(props) > 32:
            raise ValueError("不支持的提问表单")
        out = []
        for name, spec in props.items():
            if not isinstance(spec, dict) or spec.get("type") not in (
                "string",
                "boolean",
                "number",
                "integer",
            ):
                raise ValueError("不支持的表单字段")
            out.append(
                {
                    "id": name,
                    "header": clean(spec.get("title", name))[:160],
                    "question": clean(spec.get("description", p.get("message", "")))[:4000],
                    "type": spec["type"],
                    "required": name in schema.get("required", []),
                    "isSecret": spec.get("format") == "password",
                    "enum": spec.get("enum", [])[:100],
                }
            )
        return out

    async def ask(self, row, method, p):
        room, mid, key = row["room"], row["member"], row["reply"]
        cancel = (
            {"answers": {}}
            if method == "item/tool/requestUserInput"
            else {"action": "cancel", "content": None}
        )
        active = self.q.active.get((room, mid))
        if not active or active["reply"] != key:
            return cancel
        try:
            fields = self.normalize(method, p)
        except (TypeError, ValueError, KeyError):
            return cancel
        if not fields:
            return cancel
        qid = new_id("question")
        timeout = p.get("autoResolutionMs")
        timeout = timeout if type(timeout) is int and timeout >= 0 else None
        future = asyncio.get_running_loop().create_future()
        item = {
            "id": qid,
            "roomId": room,
            "memberId": mid,
            "turnKey": key,
            "stepId": self.q.trace.step_id(room, key, "question", qid),
            "method": method,
            "questions": fields,
            "isBlocking": p.get("isBlocking", True) is not False,
            "autoResolutionMs": timeout,
            "answer": None,
            "state": "pending",
            "createdAt": utc_now_iso(),
        }
        with self.s.transaction():
            self.q.trace.step(
                room,
                key,
                "approvals",
                "question",
                qid,
                "等待用户回答",
                "waiting",
                attributes={"questionId": qid},
            )
            self.s.save("question", room, qid, item, "question.requested")
        self.pending[qid] = (item, future, cancel)
        try:
            if timeout is None:
                return await future
            try:
                return await asyncio.wait_for(asyncio.shield(future), timeout / 1000)
            except TimeoutError:
                self.settle(item, "expired", None)
                return cancel
        finally:
            self.pending.pop(qid, None)
            if item["state"] == "pending":
                self.settle(item, "expired", None)

    def settle(self, item, state, public):
        item.update(state=state, answer=public, answeredAt=utc_now_iso())
        with self.s.transaction():
            self.q.trace.step(
                item["roomId"],
                item["turnKey"],
                "approvals",
                "question",
                item["id"],
                "用户已回答" if state == "answered" else "无人回答" if state == "expired" else "用户已取消",
                "done" if state == "answered" else "expired",
                attributes={"questionId": item["id"], "outcome": state},
            )
            self.s.save("question", item["roomId"], item["id"], item, "question.answered")

    def answer(self, qid, body):
        entry = self.pending.get(qid)
        if (
            not entry
            and not self.s.sql.execute(
                "SELECT 1 FROM host_objects WHERE kind='question' AND id=?", (qid,)
            ).fetchone()
        ):
            raise ApiError(404, "question_not_found", "提问不存在")
        if not entry or entry[1].done():
            raise ApiError(409, "question_closed", "提问已结束")
        item, future, cancel = entry
        if body.get("cancel") is True:
            self.settle(item, "cancelled", None)
            future.set_result(cancel)
            return item
        answers = body.get("answers")
        if not isinstance(answers, dict) or answers.keys() - {r["id"] for r in item["questions"]}:
            raise ApiError(400, "invalid_answer", "答案字段无效")
        output = {}
        public = {}
        for r in item["questions"]:
            name = r["id"]
            if name not in answers:
                if r["required"]:
                    raise ApiError(400, "invalid_answer", "缺少必填答案", field=name)
                continue
            val = answers[name]
            if item["method"] == "item/tool/requestUserInput":
                values = (
                    val.get("answers") if isinstance(val, dict) else val if isinstance(val, list) else [val]
                )
                if (
                    not isinstance(values, list)
                    or not 1 <= len(values) <= 32
                    or any(not isinstance(v, str) or len(v) > 4096 for v in values)
                ):
                    raise ApiError(400, "invalid_answer", "答案格式无效", field=name)
                if (
                    r["options"]
                    and not r["isOther"]
                    and any(v not in [o["label"] for o in r["options"]] for v in values)
                ):
                    raise ApiError(400, "invalid_answer", "请选择给出的选项")
                output[name] = {"answers": values}
            else:
                types = {"string": (str,), "boolean": (bool,), "integer": (int,), "number": (int, float)}
                if type(val) not in types[r["type"]] or (r.get("enum") and val not in r["enum"]):
                    raise ApiError(400, "invalid_answer", "表单值无效", field=name)
                output[name] = val
            public[name] = "[redacted]" if r.get("isSecret") else output[name]
        native = (
            {"answers": output}
            if item["method"] == "item/tool/requestUserInput"
            else {"action": "accept", "content": output}
        )
        if item["questions"][0].get("url"):
            native = {"action": "accept" if output.get("confirm") else "decline", "content": None}
        self.settle(item, "answered", public)
        future.set_result(native)
        return item

    def expire(self, key=None):
        for item, future, cancel in list(self.pending.values()):
            if not future.done() and (key is None or (item["roomId"], item["memberId"]) == key):
                self.settle(item, "expired", None)
                future.set_result(cancel)

    def recover(self, room):
        for item in self.s.objects("question", room):
            if item["state"] == "pending":
                self.settle(item, "expired", None)
