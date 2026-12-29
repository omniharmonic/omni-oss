"""omni-meet's chat code against pages shaped like Google Meet's chat, in a real (headless) browser.

The bot's own JavaScript (``CHAT_STATE_JS``, the chat observer) and its own typing code (``ChatKeeper``)
run unchanged against the pages in ``tests/fixtures/meet_chat``. Skipped where Playwright or a browser is
not available (the plain unit tests in test_omni_meet_chat.py always run).

THE FIXTURES ARE RECONSTRUCTIONS, NOT CAPTURES. No DOM dump of Meet's chat exists, and none was taken
from a live meeting for them; they hold no one's words.

* ``live-2026-12-07.html`` is built from what the bot is known to have matched in the private test
  meeting of 2026-12-07 (its bot.log, omni-chat.json and chat.jsonl): the panel opened, the chat box was
  found by its "Send a message" label and stated maxlength 4000, a message was read with Meet's own id
  (``spaces/…/messages/…``) and its sender's name from the group header. The text node and the send
  button follow the selectors in the code that day; whether those two matched is not known.
* ``drifted.html`` is the same chat renamed the way Meet renames things (a content-editable box with
  another label, the sender in an attribute, no ``jsname``, Enter does not send), so only the later
  strategies match.
* ``chat-off.html``: the host turned chat off for guests (the box is there but disabled).
* ``closed.html``: in the call, chat panel closed; the toolbar button opens it.
* ``unknown.html``: a chat this code does not recognise at all — the self-check must say so.

So this proves the strategies and the typing against a DOM, not against Google: the first live call
with chat replies approved is still the real test (docs/omni/meetings.md, "Checking it live").

    python3 -m unittest tests.test_omni_meet_chat_dom -v
"""

from __future__ import annotations

import glob
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PLUGIN = ROOT / "hermes/plugins/omni-meet"
FIXTURES = ROOT / "tests/fixtures/meet_chat"
PKG = "omni_meet_chat_dom_under_test"

try:
    from playwright.sync_api import sync_playwright
except Exception:  # noqa: BLE001 — not installed here
    sync_playwright = None


def load():
    for n in [n for n in sys.modules if n == PKG or n.startswith(PKG + ".")]:
        del sys.modules[n]
    spec = importlib.util.spec_from_file_location(PKG, PLUGIN / "__init__.py", submodule_search_locations=[str(PLUGIN)])
    mod = importlib.util.module_from_spec(spec)
    sys.modules[PKG] = mod
    spec.loader.exec_module(mod)
    return mod


load()
from omni_meet_chat_dom_under_test import bot_launcher, chat  # noqa: E402


def browsers():
    """Ways to get a Chromium, most preferred first: Playwright's own, then one already on this machine."""
    yield {}
    for exe in sorted(glob.glob(os.path.expanduser(
            "~/Library/Caches/ms-playwright/chromium-*/chrome-mac*/*.app/Contents/MacOS/*")), reverse=True):
        yield {"executable_path": exe}
    chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    if os.access(chrome, os.X_OK):
        yield {"executable_path": chrome}


@unittest.skipUnless(sync_playwright, "Playwright is not installed for this Python")
class ChatDom(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pw = sync_playwright().start()
        cls.browser = None
        for how in browsers():
            try:
                cls.browser = cls.pw.chromium.launch(headless=True, **how)
                break
            except Exception:  # noqa: BLE001 — that browser is not there, or may not start in this sandbox
                continue
        if cls.browser is None:
            cls.pw.stop()
            raise unittest.SkipTest("no Chromium could be started here")

    @classmethod
    def tearDownClass(cls):
        try:
            cls.browser.close()
        finally:
            cls.pw.stop()

    def setUp(self):
        self.page = self.browser.new_page()
        self.addCleanup(self.page.close)
        self.dir = tempfile.mkdtemp(prefix="omni-meet-dom-")
        self.t = {"now": 1000.0}

    def open(self, name):
        self.page.set_content((FIXTURES / name).read_text(encoding="utf-8"))
        return self.page

    def state(self):
        return self.page.evaluate(bot_launcher._chat_js(bot_launcher.CHAT_STATE_JS))

    def keeper(self):
        return bot_launcher.ChatKeeper(self.dir, clock=lambda: self.t["now"])

    def tick(self, k, times=1):
        for _ in range(times):
            self.t["now"] += bot_launcher.CHAT_PANEL_CHECK_EVERY_S
            k.tick(self.page)

    def status(self):
        return json.loads(Path(self.dir, chat.STATUS_FILE).read_text())

    def rows(self, name):
        p = Path(self.dir, name)
        return [json.loads(x) for x in p.read_text().splitlines()] if p.exists() else []

    def ask(self, text, ident="r1"):
        with open(Path(self.dir, chat.OUTBOX_FILE), "a") as f:
            f.write(json.dumps({"id": ident, "text": text, "at": self.t["now"]}) + "\n")

    # ── the chat as it was seen working ──
    def test_the_chat_seen_on_2026_12_07_is_read_with_the_first_strategies(self):
        self.open("live-2026-12-07.html")
        st = self.state()
        self.assertEqual((st["open"], st["has_input"], st["can_send"], st["max_chars"]), (True, True, True, 4000))
        self.assertEqual(st["via"], {"input": 0, "send": 0, "message": 0, "open_pressed": 0})
        self.assertEqual(bot_launcher.chat_readiness(st["open"], st["has_input"], st["can_send"], False), (True, None))
        self.page.evaluate(bot_launcher._chat_js(bot_launcher.OMNI_CHAT_OBSERVER_JS))
        got = self.page.evaluate(bot_launcher.CHAT_DRAIN_JS)
        self.assertEqual([(m["id"], m["sender"], m["text"]) for m in got], [
            ("spaces/TEST/messages/1", "Test Owner", "@omni can you see this message"),
            ("spaces/TEST/messages/2", "Test Owner", "and this second one"),
            ("spaces/TEST/messages/3", "Guest Person", "hello from a guest")])
        self.assertTrue(all(m["backlog"] for m in got), "what was there when the chat was opened is context, not a request")
        self.assertEqual(self.page.evaluate(bot_launcher.CHAT_DRAIN_JS), [], "each message once")

    def test_a_message_written_after_omni_opened_the_chat_is_a_request_and_a_reply_is_typed(self):
        self.open("live-2026-12-07.html")
        k = self.keeper()
        self.tick(k, 2)
        st = self.status()
        self.assertEqual((st["ready"], st["reason"], st["can_send"], st["max_chars"]), (True, None, True, 4000))
        self.assertEqual(chat.ready(self.dir, self.t["now"]), (True, None))
        self.assertEqual(chat.limit(self.dir, self.t["now"]), chat.MAX_CHARS, "Meet's own limit, capped at Omni's")
        self.page.wait_for_timeout(3200)                     # past the observer's backlog window
        self.page.evaluate("""() => { const g = document.createElement('div');
            g.innerHTML = '<div class="hdr"><span class="poVWob">Test Owner</span></div>' +
              '<div data-message-id="spaces/TEST/messages/9"><div jsname="dTKtvb">@omni what did we decide?</div></div>';
            document.querySelector('[data-test-list]').appendChild(g); }""")
        self.tick(k)
        rows = self.rows(chat.MESSAGES_FILE)
        self.assertEqual([(r["sender"], r["text"], r.get("backlog", False)) for r in rows][-1],
                         ("Test Owner", "@omni what did we decide?", False))
        self.assertEqual(sum(1 for r in rows if r.get("backlog")), 3)
        self.ask("We agreed to ship on Friday.")
        self.tick(k)
        self.assertEqual(self.rows(chat.RECEIPTS_FILE)[-1]["ok"], True, self.rows(chat.RECEIPTS_FILE))
        self.assertEqual(self.page.evaluate("window.__sent"), ["We agreed to ship on Friday."])
        self.assertEqual(self.page.evaluate("document.querySelector('textarea').value"), "", "nothing is left in the box")
        self.assertNotEqual(self.page.evaluate("document.activeElement && document.activeElement.tagName"), "TEXTAREA",
                            "the chat box never keeps the keyboard (the captions shortcut must stay a shortcut)")
        self.tick(k)
        self.assertEqual(self.rows(chat.MESSAGES_FILE)[-1]["sender"], "You", "its own message is read back as its own")

    # ── Meet renamed things ──
    def test_a_renamed_chat_is_still_read_and_written_by_the_later_strategies(self):
        self.open("drifted.html")
        st = self.state()
        self.assertEqual((st["open"], st["has_input"], st["can_send"]), (True, True, True))
        self.assertGreater(st["via"]["input"], 0, "the first way no longer matches: a later one does")
        self.assertGreater(st["via"]["send"], 0)
        k = self.keeper()
        self.tick(k, 2)
        self.assertEqual(self.status()["ready"], True)
        rows = self.rows(chat.MESSAGES_FILE)
        self.assertEqual([(r["sender"], r["text"]) for r in rows],
                         [("Test Owner", "@omni the renamed page still works"), ("Guest Person", "a guest writes")])
        self.ask("Typed into a renamed chat.")
        self.tick(k)
        self.assertEqual(self.rows(chat.RECEIPTS_FILE)[-1]["ok"], True, self.rows(chat.RECEIPTS_FILE))
        self.assertEqual(self.page.evaluate("window.__sent"), ["Typed into a renamed chat."],
                         "Enter did nothing here: the send button was found and pressed")

    # ── when it cannot work, it says why ──
    def test_chat_turned_off_by_the_host_is_not_ready_and_says_why(self):
        self.open("chat-off.html")
        k = self.keeper()
        self.tick(k, 2)
        st = self.status()
        self.assertEqual((st["open"], st["can_send"], st["ready"]), (True, False, False))
        self.assertIn("does not take text", st["reason"])
        self.assertEqual(chat.ready(self.dir, self.t["now"])[0], False)
        self.assertEqual(len(self.rows(chat.MESSAGES_FILE)), 3, "it can still read")

    def test_a_closed_chat_is_opened_once_and_checked(self):
        self.open("closed.html")
        k = self.keeper()
        k.tick(self.page)
        self.assertIsNone(k.ready, "still opening")
        self.tick(k, 2)
        self.assertEqual((self.status()["open"], self.status()["ready"]), (True, True))
        self.assertEqual(self.page.evaluate("document.getElementById('chat').getAttribute('aria-pressed')"), "true")
        self.tick(k, 3)
        self.assertEqual(self.page.evaluate("document.getElementById('chat').getAttribute('aria-pressed')"), "true",
                         "an open panel is never clicked shut")

    def test_a_chat_it_does_not_recognise_is_reported_not_guessed_at(self):
        self.open("unknown.html")
        k = self.keeper()
        k.tick(self.page)
        self.tick(k, bot_launcher.CHAT_OPEN_ATTEMPTS + 2)
        st = self.status()
        self.assertEqual((st["open"], st["ready"]), (False, False))
        self.assertIn("could not open the chat", st["reason"])
        self.assertIn("could not open the meeting chat", st["error"])
        self.assertEqual(chat.ready(self.dir, self.t["now"]), (False, st["reason"]))
        self.assertEqual(self.rows(chat.MESSAGES_FILE), [], "it reads nothing rather than misread who wrote what")
        self.ask("Should not be typed anywhere.")
        self.tick(k)
        self.assertEqual(self.rows(chat.RECEIPTS_FILE)[-1]["ok"], False)
        self.assertEqual(self.page.evaluate("document.querySelector('input').value"), "", "never typed into some other field")


if __name__ == "__main__":
    unittest.main()
