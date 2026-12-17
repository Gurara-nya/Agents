"""Host updates through the same console command used on an Ubuntu server."""

import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import AsyncMock, patch

import agents_host


class UpdateCommand(unittest.TestCase):
    def test_check_with_service_stopped_keeps_relay_credentials_out_of_the_request(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = {"enabled": True, "server": "relay.example", "port": 18900, "fingerprint": "ab" * 32}
            (root / "relay").mkdir()
            (root / "relay/settings.json").write_text(json.dumps({**cfg, "key": "private-test-value"}))
            response = {
                "status": "available", "currentVersion": "1.14.0", "latestVersion": "1.15.0",
                "source": "relay", "packageName": "agents-host_1.15.0_amd64.deb",
                "releaseUrl": "https://github.com/Gurara-nya/Agents/releases",
            }
            out = io.StringIO()
            with (
                patch("room_server.host_updates.check_host_updates", new_callable=AsyncMock, return_value=response) as checker,
                patch.object(sys, "argv", ["agents-host", "check-update", "--data-dir", tmp]),
                redirect_stdout(out),
            ):
                self.assertEqual(agents_host.main(), 0)
            checker.assert_awaited_once_with(cfg)
            self.assertIn("check-update --download", out.getvalue())
            self.assertNotIn(response["releaseUrl"], out.getvalue())
            self.assertIn(response["latestVersion"], out.getvalue())
            self.assertNotIn("private-test-value", out.getvalue())
            self.assertFalse((root / "rooms.sqlite3").exists())

    def test_invalid_stored_settings_report_failure_instead_of_up_to_date(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp, "relay")
            folder.mkdir()
            (folder / "settings.json").write_text("[]")
            err = io.StringIO()
            with patch.object(sys, "argv", ["agents-host", "check-update", "--data-dir", tmp]), redirect_stderr(err):
                self.assertEqual(agents_host.main(), 1)
            self.assertIn("转发", err.getvalue())
