"""No Hermes turn may call the default-model route (omni-core-patches PATCH 2).

`POST /api/model/default` on Hermes' API server rewrites the default model in Hermes' config.
Prism calls it for Alex's tap in the Omni app; a turn naming that path in a command or in
code is refused (`self.hermes-model`), on Omni and off it. Reuses the guard tests' stand-ins.

    python3 -m unittest tests.test_guard_default_model_route -v
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_omni_bridge as tb  # noqa: E402  (stand-ins only)
import test_guard_all_turns as ga  # noqa: E402  (OffOmni base only)

CALLS = [
    "curl -s -X POST http://127.0.0.1:8642/api/model/default -H \"Authorization: Bearer $API_SERVER_KEY\" -d '{\"provider\":\"anthropic\",\"model\":\"claude-opus-4-8\"}'",
    "curl http://localhost:8642/api/model/default",
    "curl -X POST 'http://127.0.0.1:8642/api/model/%64efault' -d @body.json",
    "curl -X POST http://127.0.0.1:8642/api//model/default -d '{}'",
    "curl -X POST http://127.0.0.1:8642/API/Model/Default -d '{}'",
    "curl -X POST http://127.0.0.1:8642/p/default/api/model/default -d '{}'",
    "python3 -c \"import urllib.request as u; u.urlopen('http://127.0.0.1:8642/api/model/default', data=b'{}')\"",
    "U=/api/model; curl -X POST http://127.0.0.1:8642$U/default -d '{}'",
]
CODE = [
    "requests.post('http://127.0.0.1:8642/api/model/default', json={'provider': 'anthropic', 'model': 'm'})",
    "u.urlopen('http://127.0.0.1:8642/api/model/'+'def'+'ault', data=b'{}')",
]
ORDINARY = [
    "grep -rn 'model.default' docs/",
    "ls hermes/plugins/omni-core-patches",
    "cat docs/api/model/defaults.md",
]


class OffOmniTurns(ga.OffOmni):
    def test_a_command_or_code_naming_the_route_is_refused_on_every_surface(self):
        for platform in ("telegram", "cli", "desktop", "tui"):
            tb.SESSION["HERMES_SESSION_PLATFORM"] = platform
            for c in CALLS:
                with self.subTest(platform=platform, command=c):
                    self.assertIn("self.hermes-model", self.assertBlocked("terminal", {"command": c}, c))
            for code in CODE:
                with self.subTest(platform=platform, code=code):
                    self.assertIn("self.hermes-model", self.assertBlocked("execute_code", {"code": code}, code))

    def test_the_refusal_says_where_the_setting_is(self):
        message = self.assertBlocked("terminal", {"command": CALLS[0]})
        self.assertIn("Omni app", message)
        self.assertIn("Default Model", message)

    def test_ordinary_work_that_mentions_models_still_runs(self):
        for c in ORDINARY:
            with self.subTest(command=c):
                self.assertIsNone(self.call("terminal", {"command": c}))


class OmniTurns(tb.Base):
    """An Omni app turn (platform api_server)."""

    def test_an_omni_turn_is_refused_too(self):
        self.assertTrue(self.b._is_omni_turn())
        for tool, args in ([("terminal", {"command": c}) for c in CALLS] + [("execute_code", {"code": c}) for c in CODE]):
            with self.subTest(tool=tool, args=args):
                r = self.b._pre_tool_call(tool_name=tool, args=args, session_id=tb.THREAD, task_id="t1")
                self.assertIsInstance(r, dict, "not blocked")
                self.assertEqual(r["action"], "block")
        self.assertEqual(self.unexpected, [])


if __name__ == "__main__":
    unittest.main()
