"""Python 3 standard library. Create an isolated sample project and exercise a real Windows host."""

import argparse
import getpass
import json
import secrets
import urllib.error
import urllib.request
from urllib.parse import urlencode


def exercise(base, code):
    base = base.rstrip("/") + "/api/v1/"
    token = None

    def req(method, path, body=None, headers=None, query=None):
        opts = dict(headers or {})
        if token:
            opts["Authorization"] = "Bearer " + token
        if body is not None and not isinstance(body, bytes):
            opts["Content-Type"] = "application/json"
            body = json.dumps(body, ensure_ascii=False).encode()
        url = base + path + ("?" + urlencode(query) if query else "")
        try:
            with urllib.request.urlopen(
                urllib.request.Request(url, body, opts, method=method), timeout=40
            ) as response:
                raw = response.read()
                return json.loads(raw) if response.headers.get_content_type() == "application/json" else raw
        except urllib.error.HTTPError as error:
            raise RuntimeError(
                f"{method} {path} HTTP {error.code}: " + error.read().decode(errors="replace")
            ) from error

    health = req("GET", "health")
    token = req("POST", "pair", {"deviceName": "API handoff smoke", "code": code})["deviceToken"]
    try:
        capabilities = req("GET", "capabilities")
        assert {"rounds.flow","turns.fileEvidence","autocomplete"} <= set(capabilities["features"])
        assert "providers" in req("GET","autocomplete/catalog")
        assert "etag" in req("GET","autocomplete/settings")
        assert "predictions" in req("GET","autocomplete/stats")
        project = req("POST", "projects/init", {"name": "API-Smoke-" + secrets.token_hex(4)})["project"]
        p = "projects/" + project["id"]
        files = p + "/files"
        name = "第一条记录.md"
        made = req(
            "PUT",
            files + "/text",
            {"text": "# 训练记录\n版本一\n"},
            headers={"If-None-Match": "*"},
            query={"path": name},
        )
        preview = req("GET", files + "/preview", query={"path": name})
        assert preview["kind"] == "markdown" and "版本一" in preview["text"]
        rid = req("POST", p + "/rooms", {"name": "接口验收", "memberIds": ["sol"]})["id"]
        room = "rooms/" + rid
        a = req(
            "POST", room + "/attachments/from-project", {"path": name}, headers={"If-Match": made["etag"]}
        )
        req(
            "PUT",
            files + "/text",
            {"text": "# 训练记录\n版本二\n"},
            headers={"If-Match": made["etag"]},
            query={"path": name},
        )
        msg = req(
            "POST",
            room + "/messages",
            {
                "clientMessageId": "probe-" + secrets.token_hex(8),
                "mode": "group",
                "recipients": [],
                "body": "# 训练记录\n\n- [x] 保留版本一",
                "attachmentIds": [a["id"]],
            },
        )
        message = req("GET", room + "/messages/" + msg["id"])
        assert message["attachmentIds"] == [a["id"]] and message["roundId"] == msg["id"]
        assert req("GET", room + "/rounds")["items"][0]["id"] == msg["id"]
        flow=req("GET",room+"/rounds/"+msg["id"]+"/flow")
        assert flow["nodes"][0]["meta"]["mode"]=="group" and flow["nodes"][0]["messageId"]==msg["id"]
        assert (
            req("GET", room + "/search", query={"q": "保留版本一", "scope": "messages"})["items"][0][
                "messageId"
            ]
            == msg["id"]
        )
        assert req("PATCH", room + "/view", {"rounds": {msg["id"]: True}})["rounds"][msg["id"]]
        parsed = req("GET", room + "/messages/" + msg["id"] + "/parts")
        assert [p["kind"] for p in parsed["items"]] == ["heading", "list"]
        assert parsed["items"][1]["children"][0]["checked"] and parsed["attachmentIds"] == [a["id"]]
        assert req("GET", room + "/members/sol/settings")["effective"]["accessMode"] == "workspace-write"
        assert "projects.sharedWrites" in capabilities["features"]
        assert req("POST", p + "/git/lock", {"roomId": rid, "memberId": "sol"})["writeLockMemberId"] is None
        assert "版本一" in req("GET", room + "/attachments/" + a["id"] + "/preview")["text"]
        state = req("GET", p + "/git/changes")
        staged = req(
            "POST",
            p + "/git/stage",
            {"expectedHead": state["head"], "indexVersion": state["indexVersion"], "paths": [name]},
        )
        commit = req(
            "POST",
            p + "/git/commits",
            {
                "expectedHead": staged["head"],
                "indexVersion": staged["indexVersion"],
                "message": "Record the first local checkpoint",
                "author": {"name": "API Smoke", "email": "api-smoke@example.invalid"},
            },
        )
        assert req("GET", p + "/git/log")["items"][0]["sha"] == commit["sha"]
        print(
            json.dumps(
                {
                    "hostVersion": health["version"],
                    "embeddedGit": capabilities["git"]["embedded"],
                    "project": project["path"],
                    "roomId": rid,
                    "kind": preview["kind"],
                    "firstCommit": commit["sha"],
                },
                ensure_ascii=False,
                indent=2,
            )
        )
    finally:
        req("DELETE", "device")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--base", default="http://127.0.0.1:18820")
    a = p.parse_args()
    exercise(a.base, getpass.getpass("本机托盘 6 位配对码 / Pairing code: ").strip())
