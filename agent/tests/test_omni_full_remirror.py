"""`omni-full` picks up tools a plugin registered AFTER the first mirror (incident 2026-12-07).

omni-bridge mirrors Telegram's tool list into `omni-full` a fixed few seconds after it loads.
On 2026-12-07 plugin discovery stalled for 10 s on another plugin, so omni-meet registered its
tools after that mirror and Omni ran without the seven `omni_meet_*` tools. Now, while the
guard's self-test stands, the list is read again a few times (`OMNI_BRIDGE_RESETTLE_S`).
A withdrawn toolset is never put back by this.

    python3 -m unittest tests.test_omni_full_remirror -v
"""

from __future__ import annotations

import logging
import os
import sys
import types
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_omni_bridge as tb  # noqa: E402  (stand-ins only)

MEET = ["omni_meet_attend", "omni_meet_leave", "omni_meet_status"]


class Remirror(tb.Base):
    def setUp(self):
        super().setUp()
        self.b.sandbox._reset_for_tests(True)
        self.addCleanup(self.b.sandbox._reset_for_tests, None)
        self.ctx = tb.Ctx()
        self.hermes.hooks = self.ctx.hooks
        # Telegram's platform toolsets as Hermes resolves them: the core set, and omni-meet's once it registered.
        self.platform = ["hermes-telegram"]
        config = types.ModuleType("hermes_cli.config")
        config.load_config = lambda: {}
        tools_config = types.ModuleType("hermes_cli.tools_config")
        tools_config._get_platform_tools = lambda cfg, platform, include_default_mcp_servers=True: list(self.platform)
        m = patch.dict(sys.modules, {"hermes_cli.config": config, "hermes_cli.tools_config": tools_config})
        m.start()
        self.addCleanup(m.stop)

    def late_plugin_registers(self):
        self.hermes.toolsets["omni-meet"] = {"description": "", "tools": list(MEET), "includes": []}
        self.platform.append("omni-meet")

    def settle(self):
        t = self.b._settle_thread
        if t is not None:
            t.join(20)
            self.assertFalse(t.is_alive())

    def tools(self):
        return self.hermes.toolsets["omni-full"]["tools"]

    def test_tools_registered_after_the_first_mirror_arrive_on_the_next_read(self):
        logging.disable(logging.CRITICAL)
        self.addCleanup(logging.disable, logging.NOTSET)
        self.b.register(self.ctx)
        self.settle()
        self.assertIs(self.b._guard_ok, True)
        self.assertEqual(self.tools(), ["read_file", "terminal", "web_search"])
        self.late_plugin_registers()                 # discovery was slow: omni-meet loads only now
        self.assertTrue(self.b._remirror_full_toolset())
        self.assertEqual(self.tools(), sorted(MEET + ["read_file", "terminal", "web_search"]))
        self.assertFalse(self.b._remirror_full_toolset(), "nothing new: nothing redefined")

    def test_the_settle_thread_does_it_by_itself_and_says_what_it_added(self):
        with patch.dict(os.environ, {"OMNI_BRIDGE_RESETTLE_S": "0.3"}):
            real = self.b._self_test

            def self_test_then_late_plugin():
                ok = real()
                self.late_plugin_registers()         # between the self-test and the re-read
                return ok
            with patch.object(self.b, "_self_test", self_test_then_late_plugin), self.assertLogs(self.b.logger, level="WARNING") as logs:
                self.b.register(self.ctx)
                self.settle()
        self.assertEqual(self.tools(), sorted(MEET + ["read_file", "terminal", "web_search"]))
        line = [l for l in logs.output if "brought up to Telegram's tools" in l]
        self.assertEqual(len(line), 1)
        self.assertIn("3 → 6", line[0])
        self.assertIn("omni_meet_attend", line[0])

    def test_a_withdrawn_toolset_is_never_put_back(self):
        logging.disable(logging.CRITICAL)
        self.addCleanup(logging.disable, logging.NOTSET)
        self.hermes.dispatch = False                  # Hermes does not consult the guard
        with patch.dict(os.environ, {"OMNI_BRIDGE_RESETTLE_S": "0,0.1"}):
            self.b.register(self.ctx)
            self.settle()
        self.assertIs(self.b._guard_ok, False)
        self.assertNotIn("omni-full", self.hermes.toolsets)
        self.late_plugin_registers()
        self.assertFalse(self.b._remirror_full_toolset())
        self.assertNotIn("omni-full", self.hermes.toolsets)

    def test_nothing_is_redefined_before_the_guard_was_tested(self):
        with patch.object(self.b, "_settle", lambda: None):   # the timer has not fired yet
            self.b.register(self.ctx)
        self.assertIsNone(self.b._guard_ok)
        self.late_plugin_registers()
        self.assertFalse(self.b._remirror_full_toolset())
        self.assertEqual(self.tools(), ["read_file", "terminal", "web_search"])

    def test_omnis_exceptions_stay_out_and_a_removed_tool_goes(self):
        logging.disable(logging.CRITICAL)
        self.addCleanup(logging.disable, logging.NOTSET)
        self.b.register(self.ctx)
        self.settle()
        self.hermes.toolsets["hermes-telegram"]["tools"] = ["read_file", "terminal", self.b.TOOL, *self.b.OMNI_UNANSWERABLE_TOOLS]
        self.assertTrue(self.b._remirror_full_toolset())
        self.assertEqual(self.tools(), ["read_file", "terminal"])

    def test_the_schedule_is_bounded_and_can_be_switched_off(self):
        for raw, want in ((None, [30.0, 120.0]), ("", []), ("5, x, 90000, -1, 2", [2.0, 5.0]), ("1,2,3,4,5,6,7,8", [1.0, 2.0, 3.0, 4.0, 5.0, 6.0])):
            env = {} if raw is None else {"OMNI_BRIDGE_RESETTLE_S": raw}
            with patch.dict(os.environ, env):
                if raw is None:
                    os.environ.pop("OMNI_BRIDGE_RESETTLE_S", None)
                self.assertEqual(self.b._resettle_delays(), want, raw)


if __name__ == "__main__":
    unittest.main()
