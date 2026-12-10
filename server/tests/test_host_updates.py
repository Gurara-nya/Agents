import unittest
from unittest.mock import patch

from room_server import host_updates as updates
from room_server.file_store import ApiError


def package(name, system="linux", kind="deb"):
    return {"name": name, "platform": system, "kind": kind, "url": "files/" + name,
            "size": 321, "sha256": "ab" * 32}


def release(tag, *names, **flags):
    return {"tag_name": tag, "draft": False, "prerelease": False, **flags,
            "assets": [{"name": name, "state": "uploaded"} for name in names]}


class HostUpdates(unittest.IsolatedAsyncioTestCase):
    async def test_pinned_relay_checks_host_package_version_for_this_platform(self):
        deb = "agents-host_1.10.0_amd64.deb"
        msi = "agents-host-1.7.0-windows-x64.msi"
        manifest = {"product": "agents", "version": "9.0.0", "files": [
            package(deb), package(msi, "windows", "host-msi"), package("agents-client_9.0.0_amd64.deb"),
            package("agents-host_8.0.0_arm64.deb"), package("agents-host_7.0.0_amd64.deb", "windows"),
        ]}
        cfg = {"enabled": True, "server": "127.0.0.1", "port": 18900, "fingerprint": "ab" * 32}
        for system, machine, newest, expected, status in [
            ("Linux", "x86_64", "1.10.0", deb, "available"),
            ("Windows", "AMD64", "1.7.0", msi, "upToDate"),
        ]:
            with self.subTest(system=system), patch.object(updates, "_read_json", return_value=manifest), \
                    patch.object(updates.platform, "system", return_value=system), \
                    patch.object(updates.platform, "machine", return_value=machine), \
                    patch.object(updates, "HOST_VERSION", "1.9.0"):
                result = await updates.check_host_updates(cfg)
                self.assertEqual((result["source"], result["latestVersion"], result["status"], result["packageName"]),
                                 ("relay", newest, status, expected))
                self.assertEqual(result["releaseUrl"], updates.RELEASES)
                self.assertNotIn("downloadUrl", result)

    async def test_unpinned_relay_uses_github_without_mutating_configuration(self):
        cfg = {"enabled": True, "server": "invalid", "port": 18900, "fingerprint": ""}
        name = "agents-host-1.12.0-windows-x64.msi"
        releases = [release("client-v7.0.0", name), release("host-v1.30.0", name, prerelease=True),
                    release("host-v1.40.0", name, draft=True), release("host-v1.12.0", name)]
        with patch.object(updates, "_read_json", return_value=releases) as read, \
                patch.object(updates.platform, "system", return_value="Windows"), \
                patch.object(updates.platform, "machine", return_value="AMD64"):
            result = await updates.check_host_updates(cfg)
        self.assertEqual(cfg["fingerprint"], "")
        self.assertIn("api.github.com/repos/Gurara-nya/Agents/releases", str(read.await_args))
        self.assertEqual((result["source"], result["latestVersion"], result["releaseUrl"]),
                         ("github", "1.12.0", "https://github.com/Gurara-nya/Agents/releases/tag/host-v1.12.0"))

    async def test_newest_stable_release_with_missing_asset_fails(self):
        deb = "agents-host_1.12.0_amd64.deb"
        releases = [release("host-v1.13.0", deb), release("host-v1.12.0", deb)]
        with patch.object(updates, "_read_json", return_value=releases), \
                patch.object(updates.platform, "system", return_value="Linux"), \
                patch.object(updates.platform, "machine", return_value="x86_64"), self.assertRaises(ApiError):
            await updates.check_host_updates()

    async def test_unsupported_architecture_does_not_call_network(self):
        with patch.object(updates, "_read_json") as read, \
                patch.object(updates.platform, "machine", return_value="aarch64"), self.assertRaises(ApiError):
            await updates.check_host_updates()
        read.assert_not_awaited()

    async def test_client_only_catalog_falls_back_to_named_host_release_on_another_page(self):
        cfg = {"enabled": True, "server": "127.0.0.1", "port": 18900, "fingerprint": "ab" * 32}
        client = "agents-client_2.0.0_amd64.deb"
        name = "agents-host_1.9.9_amd64.deb"
        # Upstream URLs are ignored; connections and links are derived from fixed official origins.
        github = release("host-v1.9.9", name)
        github["assets"][0]["browser_download_url"] = "https://example.org/another-program"
        responses = [
            {"product": "agents", "version": "2.0.0", "files": [package(client)]},
            [release("client-v2.0.0", client)] * updates.PAGE_SIZE,
            [github],
        ]
        with patch.object(updates.platform, "system", return_value="Linux"), \
                patch.object(updates.platform, "machine", return_value="x86_64"), \
                patch.object(updates, "_read_json", side_effect=responses) as read, \
                patch.object(updates, "HOST_VERSION", "1.9.9"):
            result = await updates.check_host_updates(cfg)
        self.assertEqual(read.await_count, 3)
        self.assertEqual((result["source"], result["status"]), ("github", "upToDate"))
        self.assertIn("GitHub", result["sourceNote"])
        self.assertEqual(result["downloadUrl"], f"https://github.com/Gurara-nya/Agents/releases/download/host-v1.9.9/{name}")

    async def test_failed_sources_do_not_report_up_to_date(self):
        client_only = [release("client-v2.0.0", "agents-client_2.0.0_amd64.deb")]
        for response, code in [(TimeoutError(), "update_check_timeout"), (OSError(), "update_source_unavailable"),
                               (client_only, "update_package_missing"), ({}, "update_manifest_invalid")]:
            with self.subTest(code=code), patch.object(updates.platform, "system", return_value="Linux"), \
                    patch.object(updates.platform, "machine", return_value="x86_64"), \
                    patch.object(updates, "_read_json", side_effect=[response]), self.assertRaises(ApiError) as failure:
                await updates.check_host_updates()
            self.assertEqual(failure.exception.code, code)

    def test_corrupt_relay_package_does_not_shadow_a_newer_version(self):
        older = package("agents-host_1.8.0_amd64.deb")
        newer = package("agents-host_1.9.0_amd64.deb")
        for override in [{"url": "https://example.org/installer"}, {"sha256": ""}, {"size": -1}]:
            manifest = {"product": "agents", "version": "4.0.0", "files": [older, {**newer, **override}]}
            with self.subTest(override=override), self.assertRaises(ApiError) as failure:
                updates._relay_package(manifest, *updates.TARGETS["Linux"])
            self.assertEqual(failure.exception.code, "update_manifest_invalid")
