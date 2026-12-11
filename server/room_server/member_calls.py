"""成员之间的往来：对话模式里，成员在自己的回合中用 send_message 点名其他成员交流、质疑或求助。

一次往来：
1. 发起者在回合里调用 send_message(to, body, intent)。宿主发布这条点名（meta.call），唤醒对方。
2. 对方回合的最终回复交回发起者（meta.callReply）。质疑、求助（或 expectReply: true）时，这条回复会再唤醒
   发起者一次，由 TA 决定接受、继续追问还是收尾。
3. 发起者这次“跟进”回合（meta.callFollowUp）的最终回复交给最初请 TA 回答的人（通常是用户），不再唤醒对方；
   要继续往来就再调用一次 send_message。

每轮（用户的一次发言）成员之间最多点名 ROUND_CALL_LIMIT 次，防止互相点名停不下来。接力、讨论、看板与指挥者
的回合有各自的交接规则，不走这里。
"""

from __future__ import annotations

from .fleet import Conflict

def allows_member_calls(message):
    return (message.get("meta") or {}).get("allowMemberCalls") is not False


INTENTS = {"talk": "交流", "challenge": "质疑", "ask": "求助"}
# 质疑和求助默认要回音：对方的回复会再唤醒发起者一次。
EXPECTS_REPLY = frozenset(("challenge", "ask"))
ROUND_CALL_LIMIT = 32
DEFAULT_NOTES = {
    "talk": "请接着处理上面这条回复。",
    "challenge": "请回应上面这条回复里对你的质疑。",
    "ask": "请帮忙解答上面这条回复里的问题。",
}
_ALIASES = {
    "talk": "talk",
    "交流": "talk",
    "讨论": "talk",
    "沟通": "talk",
    "challenge": "challenge",
    "质疑": "challenge",
    "反驳": "challenge",
    "质询": "challenge",
    "rebut": "challenge",
    "ask": "ask",
    "help": "ask",
    "求助": "ask",
    "请教": "ask",
    "帮忙": "ask",
}


def intent_of(value):
    """把 talk / challenge / ask（或对应的中文说法）规范成 intent；认不出时返回 None。"""
    if not isinstance(value, str):
        return None
    return _ALIASES.get(value.strip().casefold())


def call_options(args):
    """校验 send_message 的 intent 与 expectReply，返回 (intent, expectReply)。"""
    raw = args.get("intent")
    intent = "talk" if raw is None else intent_of(raw)
    if intent is None:
        raise ValueError("intent 须为 talk（交流）、challenge（质疑）或 ask（求助）")
    expect = args.get("expectReply")
    if expect is None:
        expect = intent in EXPECTS_REPLY
    elif type(expect) is not bool:
        raise ValueError("expectReply 须为布尔值")
    return intent, expect


class MemberCalls:
    def _meta(self, room, mid):
        return self.s.message(room, mid).get("meta") or {}

    def call_origin(self, room, source):
        """一个回合的最终回复默认交给谁：触发它的人；若是对方回应了 TA 的点名，就是最初请 TA 回答的人。"""
        src = self.s.message(room, source)
        back = (src.get("meta") or {}).get("callReply")
        origin = back.get("origin") if isinstance(back, dict) else None
        origin = origin or src["authorId"]
        return "user" if origin == "system" else origin

    def round_calls(self, room, root):
        return self.s.sql.execute(
            """SELECT count(*) FROM host_messages WHERE room=? AND round_id=?
            AND json_extract(payload,'$.meta.call.intent') IS NOT NULL""",
            (room, root),
        ).fetchone()[0]

    def new_call(self, room, member, row, targets, args):
        """send_message 点名成员时记在消息上的 meta.call；超出本轮上限时拒绝。"""
        if member in targets:
            raise ValueError("不能点名自己")
        intent, expect = call_options(args)
        src = self.s.message(room, row["source"])
        root = src.get("roundId") or src["id"]
        used = self.round_calls(room, root)
        if used >= ROUND_CALL_LIMIT:
            raise Conflict(f"这一轮成员之间已经点名 {used} 次，请把结论直接交给用户")
        return {
            "intent": intent,
            "expectReply": expect,
            "targets": targets,
            "origin": self.call_origin(room, row["source"]),
        }

    def call_route(self, row):
        """普通回合结束时的去向：(收件人, 要合并进回复 meta 的字段, 需要唤醒的成员或 None)。"""
        room, member = row["room"], row["member"]
        src = self.s.message(room, row["source"])
        meta = src.get("meta") or {}
        call = meta.get("call") if not row["task"] else None
        if isinstance(call, dict) and member in (call.get("targets") or []):
            caller = src["authorId"]
            expect = bool(call.get("expectReply"))
            reply = {
                "callId": src["id"],
                "caller": caller,
                "intent": call.get("intent") or "talk",
                "wakes": expect,
                "origin": call.get("origin") or "user",
            }
            wake = caller if expect and caller in self.s.db.get_room(room).member_ids else None
            return [caller], {"callReply": reply}, wake
        back = meta.get("callReply") if not row["task"] else None
        if isinstance(back, dict) and back.get("caller") == member:
            follow = {
                "callId": back.get("callId"),
                "replyId": src["id"],
                "with": src["authorId"],
                "intent": back.get("intent") or "talk",
            }
            return [back.get("origin") or "user"], {"callFollowUp": follow}, None
        return [src["authorId"]], {}, None

    def call_brief(self, room, member, src, row, *, manual=False):
        """提示词里的 [call] 段：这个回合因为谁的点名而来、回复会交给谁；与点名无关时为 None。

        人工席位不能调用工具，`manual` 时把“调用 send_message”换成“在回复末尾写交付块”。
        """
        text = self._call_brief(room, member, src, row)
        if text and manual:
            text = (
                text.replace("再调用一次 send_message", "在回复末尾再写一个交付块")
                .replace("用 send_message 点名", "在回复末尾写交付块点名")
                .replace("（intent：challenge 质疑 / ask 求助 / talk 交流）", "（intent 写质疑、求助或交流）")
            )
        return text

    def _call_brief(self, room, member, src, row):
        meta = src.get("meta") or {}
        name = lambda m: "用户" if m == "user" else self.s.profiles.profile(m)["name"]  # noqa: E731
        call = meta.get("call") if not row["task"] else None
        if isinstance(call, dict) and member in (call.get("targets") or []):
            caller = name(src["authorId"])
            intent = call.get("intent") or "talk"
            ask = {
                "challenge": f"{caller} 质疑了你（消息 {src['id']}）。请正面回应：被说服就明确让步，"
                "不同意就给出理由或证据，也可以修正你的说法。",
                "ask": f"{caller} 向你求助（消息 {src['id']}）。请尽力解答或提供 TA 需要的帮助，做不到就说明原因。",
                "talk": f"{caller} 找你交流（消息 {src['id']}），请回应 TA 的发言。",
            }[intent]
            route = (
                f"你的最终回复会交回给 {caller}，并唤醒 TA 继续。"
                if call.get("expectReply")
                else f"你的最终回复会交给 {caller}，不会唤醒 TA。"
            )
            return ask + route + "需要别人帮忙时，你也可以用 send_message 点名其他成员。"
        back = meta.get("callReply") if not row["task"] else None
        if isinstance(back, dict) and back.get("caller") == member:
            replier = name(src["authorId"])
            what = INTENTS.get(back.get("intent"), "点名")
            origin = name(back.get("origin") or "user")
            return (
                f"{replier} 回应了你的{what}：TA 的回应就是本轮指令，你当时的原话见引用。"
                "请据此决定接受、继续追问 / 反驳，还是收尾。"
                f"你的最终回复会交给{origin if origin == '用户' else ' ' + origin}，不会再唤醒 {replier}；"
                "要继续追问或反驳，就再调用一次 send_message。"
            )
        if src["authorId"] == "user" and not row["task"] and src.get("mode") == "fanout":
            others = [name(m) for m in src.get("to") or [] if m not in (member, "user")]
            if others:
                return (
                    f"这一轮用户同时请了 {'、'.join(others)} 回答，你们并行作答，彼此的回答完成后才会出现在圆桌。"
                    "用户要你回应、反驳或请教其中某位时，用 send_message 点名 TA（intent：challenge 质疑 / "
                    "ask 求助 / talk 交流）。TA 的回答还没出现时，可以先写出你的观点再质疑，TA 答完会收到并回应你。"
                )
        return None
