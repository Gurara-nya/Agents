"""Persistent member identities and per-table working directory assignments."""

from __future__ import annotations

import json
import re
from pathlib import Path

from .file_store import ApiError, relative
from .models import utc_now_iso
from .storage import new_id


class MemberDirectory:
    def __init__(self, store, seeds):
        self.s = store
        sql = store.sql
        from .base_tables import PROFILE

        sql.execute(PROFILE)
        sql.executescript("""

        CREATE TABLE IF NOT EXISTS member_workspaces(
            room TEXT NOT NULL REFERENCES rooms(id),member TEXT NOT NULL REFERENCES member_profiles(id),
            project TEXT REFERENCES projects(id),subdir TEXT NOT NULL DEFAULT '',version INTEGER NOT NULL DEFAULT 1,
            launched TEXT,native_cwd TEXT,evidence TEXT,checked TEXT,PRIMARY KEY(room,member));
        CREATE TABLE IF NOT EXISTS member_session_history(
            seq INTEGER PRIMARY KEY AUTOINCREMENT,room TEXT NOT NULL,member TEXT NOT NULL,
            native TEXT NOT NULL,model TEXT NOT NULL,workspace TEXT NOT NULL,ended TEXT NOT NULL);
        """)
        if "last_seen" not in {r[1] for r in sql.execute("PRAGMA table_info(member_session_history)")}:
            sql.execute("ALTER TABLE member_session_history ADD COLUMN last_seen INTEGER NOT NULL DEFAULT 0")
        sql.executemany(
            "INSERT OR IGNORE INTO member_profiles(id,name,vendor,model,builtin) VALUES(?,?,?,?,1)",
            [(key, p["name"], p["vendor"], p["model"]) for key, p in seeds.items()],
        )
        sql.commit()

    def ids(self, include_archived=False):
        return [
            r[0]
            for r in self.s.sql.execute(
                "SELECT id FROM member_profiles WHERE id!='scribe' AND NOT (builtin AND id IN ('orchestrator','@orchestrator')) AND (archived=0 OR ?) ORDER BY rowid",
                (include_archived,),
            )
        ]

    def profile(self, mid):
        r = self.s.sql.execute("SELECT * FROM member_profiles WHERE id=?", (mid,)).fetchone()
        if not r:
            raise ApiError(404, "member_not_found", "没有这个成员")
        return {
            "id": r["id"],
            "name": r["name"],
            "aliases": json.loads(r["aliases"]),
            "vendor": r["vendor"],
            "model": r["model"],
            "description": r["description"],
            "instructions": r["instructions"],
            "color": r["color"],
            "builtin": bool(r["builtin"]),
            "archived": bool(r["archived"]),
            "revision": r["version"],
            "etag": f'"profile-{r["version"]}"',
        }

    def eligible(self, mid):
        p = self.profile(mid)
        if mid == "scribe" or (p["builtin"] and mid in ("orchestrator", "@orchestrator")) or p["archived"]:
            raise ApiError(409, "member_unavailable", "请选择可参会成员")
        return p

    @staticmethod
    def summary(profile):
        return {**{k:v for k,v in profile.items() if k!="instructions"},
                "defaultModel":profile["model"],"profileEtag":profile["etag"],"status":"idle","queued":0}

    def roster(self, room):
        return [self.profile(mid) for mid in self.s.db.get_room(room).member_ids]

    def names(self, room):
        from .member_names import MemberNames

        return MemberNames(self.roster(room))

    @staticmethod
    def _fields(data, creating):
        allowed = {"name", "model", "description", "instructions", "color", "aliases"} | (
            {"id", "vendor"} if creating else {"archived"}
        )
        if not isinstance(data, dict) or not data or set(data) - allowed:
            raise ApiError(400, "invalid_profile", "成员配置中含有未知或不可变字段")
        out = {}
        for k, maximum in (("name", 80), ("model", 160), ("description", 500), ("instructions", 8000)):
            if k not in data:
                continue
            v = data[k]
            if (
                not isinstance(v, str)
                or len(v) > maximum
                or "\0" in v
                or (k in ("name", "model") and not v.strip())
            ):
                raise ApiError(400, "invalid_profile", "成员字段格式无效", field=k, maxLength=maximum)
            if k in ("name", "model") and ("\n" in v or "\r" in v):
                raise ApiError(400, "invalid_profile", "名称与模型须为单行", field=k)
            out[k] = v.strip()
        if "aliases" in data:
            values = data["aliases"]
            if (
                not isinstance(values, list)
                or len(values) > 16
                or any(not isinstance(v, str) or not 1 <= len(v.strip()) <= 40 for v in values)
            ):
                raise ApiError(400, "invalid_profile", "别名最多 16 条，每条 1–40 个字符")
            unique={}
            for alias in values:
                unique.setdefault("".join(alias.casefold().split()),alias.strip())
            out["aliases"]=json.dumps(list(unique.values()),ensure_ascii=False)
        if "color" in data:
            v = data["color"]
            if v is not None and (not isinstance(v, str) or not re.fullmatch("#[0-9a-fA-F]{6}", v)):
                raise ApiError(400, "invalid_profile", "颜色须为六位十六进制颜色值")
            out["color"] = v
        if "archived" in data:
            if type(data["archived"]) is not bool:
                raise ApiError(400, "invalid_profile", "archived 必须是布尔值")
            out["archived"] = int(data["archived"])
        return out

    @staticmethod
    def check_tag(sent, current):
        if sent is None:
            raise ApiError(428, "precondition_required", "请携带最新的 If-Match")
        if sent != current:
            raise ApiError(412, "revision_conflict", "配置已变化，请重新读取", etag=current)

    def check_aliases(self,mid,fields):
        if not {"name","aliases"}.intersection(fields):
            return
        def normalized(value):
            return "".join(value.casefold().split())
        aliases=json.loads(fields.get("aliases","[]"))
        for row in self.s.sql.execute("SELECT id,name,aliases FROM member_profiles WHERE id<>? ORDER BY id",(mid,)):
            others={normalized(v) for v in json.loads(row["aliases"])}
            for alias in aliases:
                if normalized(alias) in others or normalized(alias)==normalized(row["name"]):
                    raise ApiError(409,"alias_conflict","别名与其他成员冲突",alias=alias,memberId=row["id"])
            if "name" in fields and normalized(fields["name"]) in others:
                raise ApiError(409,"alias_conflict","名称与其他成员别名冲突",alias=fields["name"],memberId=row["id"])

    def create(self, data):
        fields = self._fields(data, True)
        mid = data.get("id") if "id" in data else new_id("member")
        if (
            not isinstance(mid, str)
            or not re.fullmatch(r"[a-z][a-z0-9_-]{0,47}", mid)
            or mid in ("user", "system", "all", "host", "scribe", "orchestrator")
        ):
            raise ApiError(400, "invalid_member_id", "成员 ID 应为小写字母开头的稳定标识")
        if data.get("vendor") == "manual":
            fields["model"] = "manual"  # 人工席位没有模型。
        if not (data.get("vendor") in ("openai","google","deepseek","manual") or isinstance(data.get("vendor"),str) and data["vendor"].startswith("acp:") and self.s.obj("acpProfile","",data["vendor"][4:],{}).get("enabled")) or not all(k in fields for k in ("name", "model")):
            raise ApiError(400, "invalid_profile", "请指定名称、运行时和模型")
        if self.s.sql.execute("SELECT 1 FROM member_profiles WHERE id=?", (mid,)).fetchone():
            raise ApiError(409, "member_exists", "该成员 ID 已存在")
        self.check_aliases(mid,fields)
        self.s.sql.execute(
            "INSERT INTO member_profiles(id,name,vendor,model,description,instructions,color,aliases) VALUES(?,?,?,?,?,?,?,?)",
            (
                mid,
                fields["name"],
                data["vendor"],
                fields["model"],
                fields.get("description", ""),
                fields.get("instructions", ""),
                fields.get("color"),
                fields.get("aliases", "[]"),
            ),
        )
        p = self.profile(mid)
        self.s.event(
            "member.profile.updated", None, {"memberId": mid, "revision": p["revision"], "archived": False,"profile": self.summary(p)}
        )
        return p

    def patch(self, mid, body, tag):
        p = self.profile(mid)
        self.check_tag(tag, p["etag"])
        fields = self._fields(body, False)
        if mid == "scribe" or (
            p["builtin"] and (mid in ("orchestrator", "@orchestrator") or fields.get("archived"))
        ):
            raise ApiError(409, "system_member", "此系统成员操作不可用")
        if fields.get("archived"):
            rooms = [r.id for r in self.s.db.list_rooms() if mid in r.member_ids]
            if rooms:
                raise ApiError(409, "member_in_use", "先将成员从使用中的圆桌移除", roomIds=rooms)
        self.check_aliases(mid,fields)
        if fields and any(p[k] != (json.loads(v) if k == "aliases" else v) for k, v in fields.items()):
            columns = ",".join(k + "=?" for k in fields)
            self.s.sql.execute(
                "UPDATE member_profiles SET " + columns + ",version=version+1 WHERE id=?",
                (*fields.values(), mid),
            )
            p = self.profile(mid)
            self.s.event(
                "member.profile.updated",
                None,
                {"memberId": mid, "revision": p["revision"], "archived": p["archived"],"profile": self.summary(p)},
            )
        return p

    def workspace_row(self, room, mid):
        return self.s.sql.execute(
            "SELECT * FROM member_workspaces WHERE room=? AND member=?", (room, mid)
        ).fetchone()

    def target(self, room, mid, private_root):
        r = self.s.db.get_room(room)
        if not r:
            raise ApiError(404, "room_not_found", "圆桌不存在")
        st = self.workspace_row(room, mid)
        pid = (st["project"] if st else None) or r.project_id
        p = self.s.db.get_project(pid)
        if not p:
            raise ApiError(404, "project_not_found", "工作项目不存在")
        sub = st["subdir"] if st else ""
        root = Path(p.path)
        settings=self.s.obj("agentSettings",room,mid,{}).get("overrides",{})
        if settings.get("isolation")=="worktree":
            owned=self.s.obj("worktree",room,mid,{})
            root=Path(private_root)/"worktrees"/room/mid
            if owned.get("projectId")!=pid or owned.get("worktreeRoot")!=str(root) or root.resolve()!=root:raise ApiError(409,"worktree_mismatch","工作树与项目登记不符")
        cwd = root / sub
        if not cwd.resolve().is_relative_to(root.resolve()):raise ApiError(409,"workspace_unavailable","工作目录已越界")
        return p, sub, cwd, st

    def validated_target(self, room, mid, assignment):
        if not isinstance(assignment, dict) or set(assignment) - {"projectId", "relativePath", "cwd"}:
            raise ApiError(400, "invalid_workspace", "工作目录配置无效")
        if "cwd" in assignment:
            raw = assignment["cwd"]
            if (
                set(assignment) != {"cwd"}
                or not isinstance(raw, str)
                or not Path(raw).is_absolute()
                or ".." in Path(raw).parts
            ):
                raise ApiError(400, "invalid_workspace", "cwd 应单独提供已登记项目内的绝对目录")
            path = Path(raw)
            roots = sorted(
                self.s.db.list_projects(), key=lambda item: len(Path(item.path).parts), reverse=True
            )
            project = next((item for item in roots if path.is_relative_to(Path(item.path))), None)
            if not project:
                raise ApiError(
                    409,
                    "workspace_not_registered",
                    "请先登记该工作目录所属的 Git 项目",
                    registerEndpoint="/api/v1/projects",
                )
            sub = path.relative_to(Path(project.path)).as_posix()
            assignment = {"projectId": project.id, "relativePath": "" if sub == "." else sub}
        r = self.s.db.get_room(room)
        pid = assignment.get("projectId") or r.project_id
        p = self.s.db.get_project(pid)
        if not p:
            raise ApiError(404, "project_not_found", "请先登记或创建工作项目")
        root = Path(p.path)
        if not root.is_absolute() or not root.is_dir() or root.resolve() != root:
            raise ApiError(409, "workspace_unavailable", "注册项目路径已移动或不可用")
        sub = assignment.get("relativePath", "")
        if not isinstance(sub, str):
            raise ApiError(400, "invalid_workspace", "relativePath 应为项目相对目录")
        path = relative(root, sub, allow_root=True)
        if not path.is_dir():
            raise ApiError(404, "directory_not_found", "成员工作目录不存在")
        return pid, path.relative_to(root).as_posix() if path != root else "", path

    def set_location(self, room, mid, pid, sub, *, reset=False):
        self.s.sql.execute(
            """INSERT INTO member_workspaces(room,member,project,subdir,version) VALUES(?,?,?,?,2)
          ON CONFLICT(room,member) DO UPDATE SET project=excluded.project,subdir=excluded.subdir,
          version=version+1,launched=NULL,native_cwd=NULL,evidence=NULL,checked=NULL""",
            (room, mid, pid, sub),
        )
        if reset:
            self.s.sql.execute(
                "UPDATE host_bindings SET native=NULL,verified=0,last_seen=0 WHERE room=? AND member=?",
                (room, mid),
            )

    def observation(self, room, mid, launched, native, evidence):
        self.s.sql.execute(
            """INSERT INTO member_workspaces(room,member,launched,native_cwd,evidence,checked)
           VALUES(?,?,?,?,?,?) ON CONFLICT(room,member) DO UPDATE SET
           launched=coalesce(excluded.launched,launched),native_cwd=excluded.native_cwd,
           evidence=excluded.evidence,checked=excluded.checked""",
            (room, mid, launched, native, evidence, utc_now_iso()),
        )

    def removed_binding(self, room, mid, native, model, workspace):
        self.s.sql.execute(
            """INSERT INTO member_session_history(room,member,native,model,workspace,ended,last_seen)
               VALUES(?,?,?,?,?,?,coalesce((SELECT last_seen FROM host_bindings WHERE room=? AND member=? AND native=?),0))""",
            (room, mid, native, model, json.dumps(workspace, ensure_ascii=False), utc_now_iso(),room,mid,native),
        )

    def past(self, room, mid):
        return [
            {
                "sessionId": r["native"],
                "model": r["model"],
                "workspace": json.loads(r["workspace"]),
                "endedAt": r["ended"],
            }
            for r in self.s.sql.execute(
                "SELECT * FROM member_session_history WHERE room=? AND member=? ORDER BY seq DESC",
                (room, mid),
            )
        ]
