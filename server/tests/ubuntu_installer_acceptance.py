"""Exercise the installed Ubuntu package and user service on a disposable CI machine."""

import argparse
import hashlib
import json
import os
import re
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout.strip()


def service(*args):
    return run("systemctl", "--user", *args)


http = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def api(path, body=None, token=None, *, method=None, tag=None):
    # Exercise the device-facing API with the same headers an Agents Relay forwards.
    headers = {"Content-Type": "application/json", "Host": "relay.invalid", "X-Forwarded-For": "192.0.2.10"}
    if token:
        headers["Authorization"] = "Bearer " + token
    if tag:
        headers["If-Match"] = tag
    req = urllib.request.Request(
        "http://127.0.0.1:18820/api/v1/" + path,
        data=json.dumps(body).encode() if body is not None else None,
        headers=headers,
        method=method,
    )
    with http.open(req, timeout=5) as res:
        return json.load(res)


def wait_for(check, description, timeout=40):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            value = check()
            if value:
                return value
        except (ConnectionError, urllib.error.URLError):
            pass
        time.sleep(0.25)
    raise RuntimeError(f"Timed out waiting for {description}")


def check_installed_update(version):
    """Use the installed console entry point with a local, pinned, public feed."""
    newest = f"{int(version.split('.')[0]) + 1}.0.0"
    name = f"agents-host_{newest}_amd64.deb"
    manifest = json.dumps({
        "product": "agents", "version": "0.0.1", "files": [
            {"name": name, "platform": "linux", "kind": "deb", "size": 1,
             "sha256": hashlib.sha256(b"x").hexdigest(), "url": "files/" + name},
        ],
    }).encode()
    requests = []

    class Feed(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append((self.path, self.headers.get("Authorization"), self.headers.get("X-Relay-Key")))
            if self.path == "/updates/v1/files/" + name:
                self.send_response(200)
                self.send_header("Content-Length", "1")
                self.end_headers()
                self.wfile.write(b"x")
                return
            if self.path != "/updates/v1/latest.json":
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(manifest)))
            self.end_headers()
            self.wfile.write(manifest)

    fixtures = Path(__file__).resolve().parent / "fixtures"
    cert = fixtures / "relay_test.crt"
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, fixtures / "relay_test.key")
    fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text(encoding="ascii"))).hexdigest()
    with tempfile.TemporaryDirectory(prefix="agents-update-") as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Feed) as feed:
        feed.socket = tls.wrap_socket(feed.socket, server_side=True)
        thread = Thread(target=feed.serve_forever, daemon=True)
        thread.start()
        try:
            root = Path(tmp)
            relay = root / "relay"
            relay.mkdir()
            (relay / "settings.json").write_text(json.dumps({
                "enabled": True, "server": "127.0.0.1", "port": feed.server_port, "fingerprint": fingerprint,
            }), encoding="utf8")
            output = run("agents-host", "check-update", "--data-dir", tmp)
            assert version in output and name in output and "转发服务器" in output, output
            assert requests == [("/updates/v1/latest.json", None, None)], requests
            assert set(root.rglob("*")) == {relay, relay / "settings.json"}
            subprocess.run(["agents-host", "check-update", "--data-dir", tmp, "--download"],
                           cwd=tmp, check=True, capture_output=True)
            assert (root / name).read_bytes() == b"x"
            assert requests[-1] == ("/updates/v1/files/" + name, None, None)
        finally:
            feed.shutdown()
            thread.join()


def acceptance(deb):
    state = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "agents-host"
    if os.getuid() == 0 or state.exists() or Path("/usr/bin/agents-host").exists():
        raise SystemExit("Use an unprivileged disposable account with no existing AgentsHost data or install.")
    version = run("dpkg-deb", "-f", deb, "Version")
    run("sudo", "dpkg", "-i", deb)
    service("daemon-reload")
    service("enable", "--now", "agents-host.service")
    try:
        wait_for(lambda: api("health")["version"] == version, "installed host")
        check_installed_update(version)
        code = run("agents-host", "pair")
        assert re.fullmatch(r"[0-9]{6}", code)
        token = api("pair", {"code": code, "deviceName": "Ubuntu package acceptance"})["deviceToken"]
        assert api("device", token=token)
        caps = api("capabilities", token=token)
        assert not caps["localClient"] and "files.revealLocal" not in caps["features"]
        settings = api("autocomplete/settings", token=token)
        stored = api("autocomplete/settings", {"providers": {"openai": {"apiKey": "qa-only-example"}}},
                     token, method="PATCH", tag=settings["etag"])
        assert stored["providers"]["openai"]["hasApiKey"]
        assert (state / "autocomplete.key").stat().st_mode & 0o777 == 0o600
        assert "/host-settings#key=" in run("agents-host", "settings")

        with tempfile.TemporaryDirectory(prefix="agents-qa-") as tmp:
            name = "跨平台 project"
            # 1.12 Windows client, non-default project parent on a Linux host.
            project = api("projects/init", {
                "name": name, "path": tmp + "\\" + name, "initialBranch": "main", "allowNonEmpty": False,
            }, token)["project"]
            assert Path(project["path"]) == Path(tmp) / name
            script = str(Path(__file__).parent.resolve() / "fixtures" / "generic_acp_fixture.py")
            runtime = api("host/acp-profiles", {
                "id": "fixture", "name": "Offline ACP", "executable": sys.executable,
                "args": [script], "readOnlyArgs": [script, "--read-only"], "models": ["default"],
            }, token)
            api("host/acp-profiles/fixture", {"enabled": True, "termsAcknowledged": True},
                token, method="PATCH", tag=runtime["etag"])
            api("members", {"id": "qatest", "name": "QA", "vendor": "acp:fixture", "model": "default"}, token)
            room = api(f"projects/{project['id']}/rooms", {"name": "Ubuntu acceptance", "memberIds": ["qatest"]}, token)
            messages = f"rooms/{room['id']}/messages"
            receipt = api(messages, {"clientMessageId": "package-qa", "mode": "direct", "recipients": ["qatest"],
                                     "body": "Reply to the package integration test."}, token)
            assert receipt["id"] == "package-qa"

            def replied():
                return any(m.get("authorId") == "qatest" and m.get("state") == "done" and m.get("body") == "fixture response"
                           for m in api(messages, token=token)["items"])

            wait_for(replied, "roundtable reply from the external ACP process")
            old_pid = service("show", "agents-host", "-p", "MainPID", "--value")
            service("stop", "agents-host")
            run("sudo", "dpkg", "-i", deb)
            service("daemon-reload")
            service("start", "agents-host")
            wait_for(lambda: api("health")["version"] == version, "restarted host")
            assert old_pid != service("show", "agents-host", "-p", "MainPID", "--value")
            assert api("device", token=token) and replied()
        print(f"Ubuntu package {version}: install, update check, systemd, pairing, Windows path, ACP turn, reinstall and history passed.")
    finally:
        service("disable", "--now", "agents-host")
        run("sudo", "dpkg", "-r", "agents-host")
        service("daemon-reload")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("package")
    acceptance(str(Path(parser.parse_args().package).resolve()))
