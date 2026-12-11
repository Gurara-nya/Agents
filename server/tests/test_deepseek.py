"""Contract regressions for Harness model IDs and native event handling without a provider."""

import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from agy_acp.models import ConfigOption
from room_server.deepseek import DeepSeekHarness
from room_server.file_store import ApiError
from room_server.native import NativeFailure

from agy_acp import AcpRpcError


class HarnessContract(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        with patch("room_server.deepseek.find_dsh", return_value="dsh"):
            self.peer = DeepSeekHarness(".")
        self.peer.sid = "native-fixture"

    async def test_provider_model_identity_and_effort_readback(self):
        first = '["deepseek-official","model-a"]'
        other = '["custom-provider","model-a"]'

        def options(model, effort):
            return ConfigOption.from_list(
                [
                    {
                        "id": "model",
                        "currentValue": model,
                        "options": [{"value": first}, {"value": other}],
                    },
                    {
                        "id": "thinking",
                        "category": "thought_level",
                        "currentValue": effort,
                        "options": [{"value": "off"}, {"value": "high"}],
                    },
                ]
            )

        self.peer.client.set_config_option = AsyncMock(
            side_effect=[options(other, "off"), options(other, "high")]
        )
        selected = await self.peer.select_options(options(first, "off"), other, "highest")
        models, details = self.peer.catalog_data(selected)
        self.assertEqual([m["id"] for m in models], ["model-a", other])
        self.assertEqual(
            (details["model"], details["defaultReasoningEffort"]), (other, "high")
        )
        with self.assertRaises(ApiError):
            await self.peer.select_options(selected, first)
        with self.assertRaises(ApiError):
            await self.peer.select_options(selected, other, "unsupported")

    async def test_provider_auth_failure_and_cancel_are_terminal(self):
        self.peer.client.prompt = AsyncMock(
            side_effect=[
                AcpRpcError(-32603, "invalid API key secret-fixture"),
                AcpRpcError(-32800, "cancelled"),
            ]
        )
        with self.assertRaisesRegex(NativeFailure, "提供方认证失败") as failure:
            await self.peer.run("hello", AsyncMock(), AsyncMock())
        self.assertNotIn("secret-fixture", str(failure.exception))
        with self.assertRaises(InterruptedError):
            await self.peer.run("hello", AsyncMock(), AsyncMock())
        self.assertEqual(self.peer.client.prompt.await_count, 2)

    async def test_only_active_asking_session_can_request_approval(self):
        self.peer.approve = AsyncMock(return_value="once")
        req = SimpleNamespace(
            session_id="other",
            tool_call={},
            options=[
                SimpleNamespace(option_id="once", name="Allow", kind="allow_once")
            ],
        )
        self.peer._approval_policy = "ask"
        self.assertEqual(
            (await self.peer._permission(req))["outcome"]["outcome"], "cancelled"
        )
        req.session_id = self.peer.sid
        self.assertEqual(
            (await self.peer._permission(req))["outcome"]["optionId"], "once"
        )
        self.peer._approval_policy = "never"
        self.assertEqual(
            (await self.peer._permission(req))["outcome"]["outcome"], "cancelled"
        )
        self.peer.approve.assert_awaited_once()
