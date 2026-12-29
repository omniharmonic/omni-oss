"""scripts/omni_propose.py: a message draft that STARTS an iMessage/SMS conversation (2026-12-08).

The payload names an address instead of a conversation: {newConversation: {handle, network?}, body}.
Prism normalises and checks it (and refuses it when a conversation with that address exists); the
script only shapes it and refuses obviously incomplete drafts before anything reaches the gateway.
"""
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import omni_propose  # noqa: E402


class NewConversationCliTest(unittest.TestCase):
    def run_main(self, argv):
        with mock.patch.object(omni_propose, "propose", return_value={"ok": True}) as p, mock.patch("builtins.print"):
            code = omni_propose.main(argv)
        return code, p

    def test_new_handle_builds_a_new_conversation_payload(self):
        code, p = self.run_main(["message", "--new-handle", "+15555550177", "--body", "Hello Robin"])
        self.assertEqual(code, 0)
        self.assertEqual(p.call_args[0][:2], ("message", {"newConversation": {"handle": "+15555550177"}, "body": "Hello Robin"}))
        code, p = self.run_main(["message", "--new-handle", "+15555550177", "--network", "sms", "--body", "hi"])
        self.assertEqual(p.call_args[0][1]["newConversation"], {"handle": "+15555550177", "network": "sms"})

    def test_room_still_works_and_excludes_new_handle(self):
        code, p = self.run_main(["message", "--room", "any;-;+15555550142", "--body", "hi"])
        self.assertEqual(p.call_args[0][1], {"roomId": "any;-;+15555550142", "body": "hi"})
        with mock.patch("sys.stderr"), self.assertRaises(SystemExit):
            omni_propose.main(["message", "--room", "!r:x", "--new-handle", "+15555550177", "--body", "hi"])
        with mock.patch("sys.stderr"), self.assertRaises(SystemExit):
            omni_propose.main(["message", "--body", "hi"])

    def test_incomplete_new_conversation_is_refused_before_the_gateway(self):
        calls = []

        def transport(url, data, headers):
            calls.append(url)
            return 201, b'{"id":"apr_1","digest":"x","status":"pending"}'
        with mock.patch.object(omni_propose, "gateway", return_value="http://127.0.0.1:1"), \
                mock.patch.object(omni_propose, "_token", return_value="t"):
            with self.assertRaises(omni_propose.ProposeError):
                omni_propose.propose("message", {"newConversation": {"handle": "+15555550177"}}, transport=transport)
            with self.assertRaises(omni_propose.ProposeError):
                omni_propose.propose("message", {"newConversation": "+15555550177", "body": "hi"}, transport=transport)
            self.assertEqual(calls, [])
            omni_propose.propose("message", {"newConversation": {"handle": "+15555550177"}, "body": "hi"}, transport=transport)
            self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
