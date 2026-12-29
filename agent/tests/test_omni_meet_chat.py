"""omni-meet in the meeting chat (meeting-assistant spec, Phase 5): Omni reads the chat, and answers
Alex's message that names it — typed into the chat — only where chat replies are approved.

Offline: no browser, no Google, no model, no network. Meet's page is a fake; what the real chat's markup
looks like is NOT tested here (bot_launcher.CHAT_SELECTORS holds every assumption about it).

    python3 -m unittest tests.test_omni_meet_chat -v
"""

from __future__ import annotations

import importlib.util
import json
import os
import sys
import tempfile
import time
import types
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
PLUGIN = ROOT / "hermes/plugins/omni-meet"
PKG = "omni_meet_chat_under_test"


def load():
    for n in [n for n in sys.modules if n == PKG or n.startswith(PKG + ".")]:
        del sys.modules[n]
    spec = importlib.util.spec_from_file_location(PKG, PLUGIN / "__init__.py", submodule_search_locations=[str(PLUGIN)])
    mod = importlib.util.module_from_spec(spec)
    sys.modules[PKG] = mod
    spec.loader.exec_module(mod)
    return mod


load()
from omni_meet_chat_under_test import assistant, bot_launcher, chat, conductor, gcal, meetbot, rules, store, tools  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
import omni_meet_fakes as fakes  # noqa: E402


def line(ts, sender, text, ident=None, **more):
    return json.dumps(dict({"ts": ts, "sender": sender, "text": text, "id": ident or "%s|%s" % (sender, text)}, **more))


# ── rules ───────────────────────────────────────────────────────────────────

class ChatRules(unittest.TestCase):
    def test_parse_keeps_line_numbers_and_skips_what_is_not_a_message(self):
        text = "\n".join([line(100.0, "Dana", "hello"), "not json", json.dumps({"ts": "x", "text": "bad"}),
                          json.dumps([1, 2]), line(101.5, "Alex Morgan", "  @omni recap?  ", backlog=True),
                          json.dumps({"ts": 102, "sender": None, "text": "no sender"}),
                          json.dumps({"ts": 103, "sender": "Dana", "text": "  "})])
        got = rules.parse_chat(text)
        self.assertEqual([(c.index, c.speaker, c.text, c.backlog) for c in got],
                         [(0, "Dana", "hello", False), (4, "Alex Morgan", "@omni recap?", True), (5, "", "no sender", False)])
        self.assertEqual(got[0].ts, 100.0)
        self.assertRegex(got[0].clock, r"^\d\d:\d\d:\d\d$")
        self.assertEqual(rules.parse_chat(""), [])

    def test_a_message_addresses_omni_by_its_whole_name_only(self):
        def named(text, sender="Alex Morgan", **more):
            return bool(rules.addressed_chat(rules.parse_chat(line(1.0, sender, text, **more)), ["Omni"]))
        for text in ("@omni what did we decide?", "Omni, recap please", "thanks OMNI!", "can you check, omni?", "@Omni"):
            self.assertTrue(named(text), text)
        for text in ("the omnibus bill", "omnipresent", "I'm new.", "on knee", "@omniharmonic is my handle", "hello all"):
            self.assertFalse(named(text), text)
        self.assertFalse(named("omni here", sender="You"), "Omni's own message")
        self.assertFalse(named("omni here", sender="Omni"))
        self.assertFalse(named("@omni old question", backlog=True), "already there when Omni opened the chat")
        self.assertTrue(named("@omni hi", sender="Dana"), "who may be answered is the conductor's decision")

    def test_the_two_messages_from_the_2026_12_08_call_are_his_and_address_omni(self):
        # chat.jsonl of that call, as the bot wrote it (ids shortened). Omni joins as its own account, so
        # his messages carry his display name, not "You". Both were seen; chat replies were simply not on.
        real = "\n".join([
            json.dumps({"ts": 1796764883.479968, "sender": "Alex Morgan",
                        "text": "@omni what is the name of this event we’re in right now?", "id": "spaces/x/messages/1"}),
            json.dumps({"ts": 1796764953.0748448, "sender": "Alex Morgan", "text": "Hey, Omni, can you read this?",
                        "id": "spaces/x/messages/2"})])
        found = rules.addressed_chat(rules.parse_chat(real), ["Omni"])
        self.assertEqual(len(found), 2)
        self.assertTrue(all(assistant.is_owner(c.speaker) for c in found))
        for text in ("@Omni can you read this?", "Hey Omni can you read this", "Omni, can you read this?",
                     "can you read this, omni", "@omni what is this?", "(omni) are you there"):
            self.assertTrue(rules.addressed_chat(rules.parse_chat(line(1.0, "Alex Morgan", text)), ["Omni"]), text)

    def test_after_index_skips_what_was_seen(self):
        msgs = rules.parse_chat("\n".join([line(1.0, "Alex Morgan", "@omni one"), line(2.0, "Alex Morgan", "@omni two")]))
        self.assertEqual([c.text for c in rules.addressed_chat(msgs, ["Omni"], after_index=0)], ["@omni two"])
        self.assertEqual(rules.addressed_chat(msgs, ["Omni"], after_index=1), [])


class ChatText(unittest.TestCase):
    def test_a_chat_reply_is_plain_one_paragraph_and_at_most_a_thousand_characters(self):
        raw = "## Summary\n- **First**, see [the note](https://x.io/a).\n- Second point.\n\n" + "More words here. " * 200
        out = assistant.to_chat(raw)
        self.assertTrue(out.startswith("Summary First, see the note. Second point."))
        self.assertLessEqual(len(out), 1000)
        self.assertNotRegex(out, r"[*_`#>|\n]|https?://")
        self.assertLessEqual(len(assistant.to_chat("x" * 5000)), 1000, "no sentence to cut at: still capped")
        short = assistant.to_chat(raw, 500)
        self.assertLessEqual(len(short), 500)
        self.assertTrue(short.endswith("."), "cut at the end of a sentence")
        self.assertLessEqual(len(assistant.to_chat(raw, 5000)), 1000, "never more than the ceiling")
        self.assertEqual(assistant.CHAT_MAX_CHARS, 1000)
        self.assertEqual(assistant.CHAT_MAX_CHARS, chat.MAX_CHARS)
        self.assertEqual(assistant.CHAT_MAX_CHARS, bot_launcher.CHAT_MAX_CHARS)

    def test_the_chat_turn_is_told_who_can_read_the_chat(self):
        caps = rules.parse_transcript("[10:00:00] Dana: we ship friday")
        msgs = rules.parse_chat("\n".join([line(1.0, "Dana", "link is in the doc"), line(2.0, "Alex Morgan", "@omni recap?")]))
        p = assistant.turn_prompt("Partner sync", caps, "@omni recap?", False, ["Earlier reply."], medium="chat", chat=msgs)
        self.assertIn("TYPED into the meeting's chat", p)
        self.assertIn("EVERYONE IN THIS CALL CAN READ THE CHAT", p)
        self.assertIn("Answer from his vault and notes as usual", p, "others present: vault knowledge is still fine")
        self.assertIn("Leave out only those parts and give the rest of the answer", p)
        self.assertNotIn("this chat is his alone", p)
        self.assertNotIn("you may say anything", p)
        self.assertNotIn("SPOKEN ALOUD", p)
        # A chat that is his alone (conductor.chat_is_private) is answered as fully as the Omni app.
        mine = assistant.turn_prompt("Private test", caps, "@omni what's my calendar like tomorrow?", True, medium="chat")
        self.assertIn("this chat is his alone", mine)
        self.assertIn("Never write a credential", mine)
        self.assertNotIn("EVERYONE IN THIS CALL CAN READ THE CHAT", mine)
        self.assertIn("Dana: link is in the doc", p)
        self.assertIn("we ship friday", p)
        self.assertIn("- Earlier reply.", p)
        self.assertIn("at most 1000 characters", p)
        self.assertIn("at most 500 characters", assistant.turn_prompt("T", caps, "@omni hi", False, medium="chat", chat_limit=500))
        voice = assistant.turn_prompt("Partner sync", caps, "Omni, recap?", True)
        self.assertIn("SPOKEN ALOUD", voice)
        self.assertNotIn("Recent meeting chat", voice)

    def test_the_chat_privacy_review_does_not_trust_who_asked(self):
        self.assertIn("POST IN THE CHAT", assistant.PRIVACY_SYSTEM_CHAT)
        self.assertIn("as if anyone could have asked", assistant.PRIVACY_SYSTEM_CHAT)
        self.assertIn("SAY ALOUD", assistant.PRIVACY_SYSTEM)
        for system in (assistant.PRIVACY_SYSTEM, assistant.PRIVACY_SYSTEM_CHAT):
            self.assertIn('{"ok": true|false', system)
            self.assertIn("contact details", system)

    def test_the_privacy_review_judges_leaks_not_vault_knowledge(self):
        """2026-12-09: "takeaways from my last call" was refused as "specific schedule deadlines from a
        private call". The review now judges what a message reveals, not where it came from: project
        status, plans and deadlines pass; calendar entries, mail, money and contacts still do not."""
        for system in (assistant.PRIVACY_SYSTEM, assistant.PRIVACY_SYSTEM_CHAT):
            self.assertIn("Judge only what the text reveals, never where it came from", system)
            self.assertIn("not to keep his knowledge to himself", system)
            self.assertIn("status, plans, decisions, next steps and deadlines for the work", system)
            self.assertIn("what was discussed or decided in his meetings", system)
            self.assertIn("news and markets", system)
            for still_private in ("his calendar (who he is meeting, when or where) or his availability",
                                  "what someone wrote to him in an email or message", "deal or contract terms",
                                  "credentials or secrets", "another person's private details", "health"):
                self.assertIn(still_private, system)
            self.assertNotIn("in general terms", system, "the old wording that refused a project's status")
        # The turn draws the same line, so it does not pre-emptively hold back what the review would pass.
        for medium in ("voice", "chat"):
            p = assistant.turn_prompt("T", [], "q", False, medium=medium)
            self.assertIn("his projects and their status, plans and deadlines", p)
            self.assertIn("calendar entries (who he meets, when or where)", p)


# ── the files shared with the bot ───────────────────────────────────────────

class ChatFiles(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="omni-meet-chat-")

    def answer(self, **receipt):
        """A sleep() that plays the bot: on the first wait it answers the newest outbox line."""
        def sleep(_s):
            rows = [json.loads(x) for x in Path(self.dir, chat.OUTBOX_FILE).read_text().splitlines()]
            with open(Path(self.dir, chat.RECEIPTS_FILE), "a") as f:
                f.write("garbage\n" + json.dumps(dict({"id": rows[-1]["id"], "at": time.time()}, **receipt)) + "\n")
        return sleep

    def test_post_hands_the_bot_one_line_and_waits_for_its_receipt(self):
        chat.post(self.dir, "  Here is\nthe recap. ", sleep=self.answer(ok=True, error=None))
        rows = [json.loads(x) for x in Path(self.dir, chat.OUTBOX_FILE).read_text().splitlines()]
        self.assertEqual([r["text"] for r in rows], ["Here is the recap."])
        self.assertTrue(rows[0]["id"] and rows[0]["at"])

    def test_post_fails_loudly(self):
        with self.assertRaisesRegex(chat.ChatError, "host turned chat off"):
            chat.post(self.dir, "Hello.", sleep=self.answer(ok=False, error="the host turned chat off"))
        t = {"now": 1000.0}
        with self.assertRaisesRegex(chat.ChatError, "did not confirm"):
            chat.post(self.dir, "Hello.", timeout=5, sleep=lambda s: t.update(now=t["now"] + 1), clock=lambda: t["now"])
        size = Path(self.dir, chat.OUTBOX_FILE).stat().st_size
        for bad in ("", "   ", "x" * 1001):
            with self.assertRaises(chat.ChatError):
                chat.post(self.dir, bad)
        with self.assertRaises(chat.ChatError):
            chat.post(os.path.join(self.dir, "missing"), "Hello.")
        with self.assertRaises(chat.ChatError):
            chat.post(None, "Hello.")
        self.assertEqual(Path(self.dir, chat.OUTBOX_FILE).stat().st_size, size, "a refused message never reaches the bot")

    def test_problem_is_what_the_bot_says_now(self):
        self.assertIsNone(chat.problem(self.dir))
        self.assertIsNone(chat.problem(None))
        Path(self.dir, chat.STATUS_FILE).write_text(json.dumps({"at": 1000.0, "open": False, "error": "no chat button"}))
        self.assertEqual(chat.problem(self.dir, now=1010.0), "no chat button")
        self.assertIsNone(chat.problem(self.dir, now=1000.0 + chat.STATUS_FRESH_S + 1), "an old report says nothing about now")
        Path(self.dir, chat.STATUS_FILE).write_text(json.dumps({"at": 1000.0, "open": True, "error": None}))
        self.assertIsNone(chat.problem(self.dir, now=1001.0))
        Path(self.dir, chat.STATUS_FILE).write_text("[]")
        self.assertIsNone(chat.problem(self.dir, now=1001.0))

    def test_the_length_limit_is_meets_own_when_the_bot_could_read_it(self):
        self.assertEqual(chat.limit(self.dir), chat.DEFAULT_CHARS)
        self.assertEqual(chat.limit(None), chat.DEFAULT_CHARS)
        status = Path(self.dir, chat.STATUS_FILE)
        for stated, want in ((2000, 1000), (800, 800), (None, 500), (0, 500), ("900", 500), (True, 500)):
            status.write_text(json.dumps({"at": 1000.0, "open": True, "max_chars": stated, "error": None}))
            self.assertEqual(chat.limit(self.dir, now=1001.0), want, stated)
        status.write_text(json.dumps({"at": 1000.0, "open": True, "max_chars": 800, "error": None}))
        self.assertEqual(chat.limit(self.dir, now=1000.0 + chat.STATUS_FRESH_S + 1), chat.DEFAULT_CHARS)
        self.assertLessEqual(chat.DEFAULT_CHARS, chat.MAX_CHARS)

    def test_reset_and_read(self):
        self.assertEqual(chat.read(self.dir), "")
        self.assertEqual(chat.read(None), "")
        for name in (chat.MESSAGES_FILE, chat.OUTBOX_FILE, chat.RECEIPTS_FILE, chat.STATUS_FILE):
            Path(self.dir, name).write_text("x\n")
        Path(self.dir, "transcript.txt").write_text("kept")
        self.assertEqual(chat.read(self.dir), "x\n")
        chat.reset(self.dir)
        self.assertEqual(sorted(os.listdir(self.dir)), ["transcript.txt"])
        chat.reset(None)

    def test_names_are_the_same_on_both_sides(self):
        self.assertEqual((chat.MESSAGES_FILE, chat.OUTBOX_FILE, chat.RECEIPTS_FILE, chat.STATUS_FILE),
                         (bot_launcher.CHAT_MESSAGES_FILE, bot_launcher.CHAT_OUTBOX_FILE,
                          bot_launcher.CHAT_RECEIPTS_FILE, bot_launcher.CHAT_STATUS_FILE))
        self.assertLess(bot_launcher.CHAT_OUTBOX_MAX_AGE_S + 15, chat.SEND_TIMEOUT_S,
                        "a message the conductor gave up on is too old for the bot to type")


# ── the bot's side: a fake Meet page ────────────────────────────────────────

class FakeMeet:
    """Meet's page as the keepers use it: the chat button toggles the panel, the observer queues
    messages, the chat box takes text and Enter."""

    def __init__(self, in_call=True, button=True, opens=True, chat_on=True, enter_sends=True, send_button=True,
                 max_chars=None):
        self.in_call, self.button, self.opens, self.chat_on, self.max_chars = in_call, button, opens, chat_on, max_chars
        self.enter_sends, self.send_button = enter_sends, send_button
        self.open, self.installed, self.captions = False, False, False
        self.queue, self.box, self.sent, self.log = [], "", [], []
        self.keyboard = types.SimpleNamespace(press=self._key)

    def _key(self, key):
        self.log.append("key:" + key)
        self.captions = True

    def _toggle(self):
        self.log.append("click:chat")
        if self.opens:
            self.open = not self.open

    def locator(self, css):
        page = self

        class Loc:
            def __init__(self, n, click=None):
                self.n, self._click = n, click
                self.first = self

            def count(self):
                return self.n

            def is_visible(self):
                return self.n > 0

            def click(self, timeout=None):
                self._click()

            def fill(self, text, timeout=None):
                page.log.append("fill:" + text)
                page.box = text[:page.max_chars] if page.max_chars else text

            def press(self, key, timeout=None):
                page.log.append("press:" + key)
                if page.enter_sends:
                    page._send()

            def input_value(self, timeout=None):
                return page.box
        if "eave call" in css:
            return Loc(1 if self.in_call else 0)
        if any(label in css for label in bot_launcher.CHAT_BUTTON_LABELS):
            return Loc(1 if self.button else 0, self._toggle)
        if css == bot_launcher.CHAT_SELECTORS["input"]:
            return Loc(1 if self.open and self.chat_on else 0)
        if css == bot_launcher.CHAT_SELECTORS["send"]:
            return Loc(1 if self.send_button else 0, lambda: (self.log.append("click:send"), self._send()))
        return Loc(0)

    def _send(self):
        self.sent.append(self.box)
        self.box = ""

    def evaluate(self, js, *a):
        if js == bot_launcher._chat_js(bot_launcher.CHAT_STATE_JS):
            return {"open": self.open, "can_send": self.open and self.chat_on, "installed": self.installed,
                    "max_chars": self.max_chars if self.open and self.chat_on else None}
        if js == bot_launcher._chat_js(bot_launcher.OMNI_CHAT_OBSERVER_JS):
            self.installed = True
            return None
        if js == bot_launcher.CHAT_DRAIN_JS:
            out, self.queue = self.queue, []
            return out
        if "activeElement" in js:
            self.log.append("blur")
            return None
        if js == bot_launcher.OMNI_CAPTION_OBSERVER_JS or js == "!!window.__hermesMeetInstalled":
            return True
        if 'aria-label=\\"Captions\\"' in js or "aria-label=\"Captions\"" in js:
            return self.captions
        return None


class Bot(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="omni-meet-bot-")
        self.t = {"now": 1000.0}
        self.reports = []

    def keeper(self):
        return bot_launcher.ChatKeeper(self.dir, clock=lambda: self.t["now"], report=self.reports.append)

    def step(self, k, page, seconds=5.0):
        self.t["now"] += seconds
        k.tick(page)

    def rows(self, name):
        try:
            return [json.loads(x) for x in Path(self.dir, name).read_text().splitlines()]
        except OSError:
            return []

    def status(self):
        return json.loads(Path(self.dir, chat.STATUS_FILE).read_text())

    def ask(self, text, at=None, ident="r1"):
        with open(Path(self.dir, chat.OUTBOX_FILE), "a") as f:
            f.write(json.dumps({"id": ident, "text": text, "at": self.t["now"] if at is None else at}) + "\n")

    def test_opens_the_chat_once_installs_the_reader_and_lets_go_of_the_keyboard(self):
        page, k = FakeMeet(), self.keeper()
        k.tick(page)
        self.assertTrue(page.open)
        self.assertEqual(page.log, ["click:chat", "blur"], "the chat box never keeps the keyboard")
        self.step(k, page)
        self.assertTrue(page.installed)
        for _ in range(4):
            self.step(k, page)
        self.assertEqual(page.log.count("click:chat"), 1, "an open panel is never clicked again")
        self.assertEqual(self.status()["open"], True)
        self.assertIsNone(self.status()["error"])
        page.open, page.installed = False, False          # Meet re-rendered: the panel is closed, the reader gone
        self.step(k, page)
        self.step(k, page)
        self.assertTrue(page.open and page.installed, "reopened and reinstalled")

    def test_nothing_before_the_call(self):
        page, k = FakeMeet(in_call=False), self.keeper()
        k.tick(page)
        self.assertEqual(page.log, [])
        self.assertFalse(os.path.exists(Path(self.dir, chat.STATUS_FILE)))

    def test_a_chat_it_cannot_open_is_reported_and_not_clicked_forever(self):
        for page in (FakeMeet(button=False), FakeMeet(opens=False)):
            self.reports.clear()
            k = self.keeper()
            k.tick(page)
            for _ in range(8):
                self.step(k, page)
            self.assertLessEqual(page.log.count("click:chat"), bot_launcher.CHAT_OPEN_ATTEMPTS)
            self.assertIn("could not open the meeting chat", self.status()["error"])
            self.assertIn("could not open the meeting chat", self.reports[-1])
        page.opens = True                                  # it works again (the keeper sees the panel open)
        page.open = True
        self.step(k, page)
        self.assertIsNone(self.status()["error"])
        self.assertIsNone(self.reports[-1])

    def test_a_reader_that_keeps_failing_is_reported(self):
        page, k = FakeMeet(), self.keeper()
        k.tick(page)
        page.evaluate = lambda js, *a: (_ for _ in ()).throw(RuntimeError("page crashed"))
        self.step(k, page)
        self.step(k, page)
        self.assertIsNone(self.status()["error"], "one or two bad ticks are a hiccup")
        self.step(k, page)
        self.assertIn("keeps failing (RuntimeError)", self.status()["error"])

    def test_each_message_is_written_once_also_after_a_rejoin(self):
        page, k = FakeMeet(), self.keeper()
        k.tick(page)
        page.queue = [{"id": "m1", "sender": "Dana", "text": "old  news", "backlog": True},
                      {"id": "m2", "sender": "Alex Morgan", "text": "@omni  recap?", "backlog": False},
                      {"id": "m2", "sender": "Alex Morgan", "text": "@omni recap?", "backlog": False},
                      {"id": "", "sender": "Dana", "text": "no id"}, {"id": "", "sender": "Dana", "text": "no id"},
                      {"id": "m3", "sender": "Dana", "text": "   "}, "junk"]
        self.step(k, page)
        got = self.rows(chat.MESSAGES_FILE)
        self.assertEqual([(r["sender"], r["text"], r.get("backlog", False)) for r in got],
                         [("Dana", "old news", True), ("Alex Morgan", "@omni recap?", False), ("Dana", "no id", False)])
        self.assertEqual(got[1]["ts"], self.t["now"])
        self.assertEqual(set(got[0]) - {"backlog"}, {"ts", "sender", "text", "id"})
        again = self.keeper()                               # the bot was restarted; Meet shows the history again
        page2 = FakeMeet()
        again.tick(page2)
        page2.queue = [{"id": "m2", "sender": "Alex Morgan", "text": "@omni recap?", "backlog": True},
                       {"id": "m9", "sender": "Dana", "text": "new one", "backlog": False}]
        self.step(again, page2)
        self.assertEqual([r["text"] for r in self.rows(chat.MESSAGES_FILE)], ["old news", "@omni recap?", "no id", "new one"])
        parsed = rules.parse_chat(chat.read(self.dir))
        self.assertEqual([c.text for c in rules.addressed_chat(parsed, ["Omni"])], ["@omni recap?"])

    def test_types_a_reply_and_says_so(self):
        page, k = FakeMeet(), self.keeper()
        k.tick(page)
        self.ask("Here is  the recap.")
        self.step(k, page, 1.0)
        self.assertEqual(page.sent, ["Here is the recap."])
        self.assertEqual(page.log[-3:], ["fill:Here is the recap.", "press:Enter", "blur"])
        r = self.rows(chat.RECEIPTS_FILE)
        self.assertEqual([(x["id"], x["ok"], x["error"]) for x in r], [("r1", True, None)])
        self.step(k, page, 1.0)
        self.assertEqual(len(page.sent), 1, "typed once")

    def test_enter_did_nothing_so_the_send_button_is_pressed(self):
        page, k = FakeMeet(enter_sends=False), self.keeper()
        k.tick(page)
        self.ask("Hello.")
        self.step(k, page, 1.0)
        self.assertEqual(page.sent, ["Hello."])
        self.assertIn("click:send", page.log)
        self.assertTrue(self.rows(chat.RECEIPTS_FILE)[0]["ok"])

    def test_what_meet_does_not_take_is_refused_and_never_left_in_the_box(self):
        page, k = FakeMeet(enter_sends=False, send_button=False), self.keeper()
        k.tick(page)
        self.ask("Hello.")
        self.step(k, page, 1.0)
        self.assertEqual((page.sent, page.box), ([], ""))
        self.assertEqual(self.rows(chat.RECEIPTS_FILE)[0]["error"], "Meet did not take the message")

    def test_meets_own_limit_is_reported_and_a_reply_it_would_cut_is_not_sent(self):
        page, k = FakeMeet(max_chars=20), self.keeper()
        k.tick(page)
        self.step(k, page)
        self.assertEqual(self.status()["max_chars"], 20)
        self.assertEqual(chat.limit(self.dir, now=self.t["now"]), 20)
        self.ask("This reply is longer than twenty characters.")
        self.step(k, page, 1.0)
        self.assertEqual((page.sent, page.box), ([], ""), "half a reply is never sent")
        self.assertIn("did not take the whole message", self.rows(chat.RECEIPTS_FILE)[0]["error"])
        self.ask("Short enough.", ident="r2")
        self.step(k, page, 1.0)
        self.assertEqual(page.sent, ["Short enough."])

    def test_no_chat_box_too_old_too_long_and_lines_from_before_are_not_typed(self):
        self.ask("From an earlier bot process.", ident="old")
        page, k = FakeMeet(chat_on=False), self.keeper()
        k.tick(page)
        self.ask("Hello.", ident="a")
        self.step(k, page, 1.0)
        page.chat_on = True
        self.ask("Too late.", at=self.t["now"] - bot_launcher.CHAT_OUTBOX_MAX_AGE_S - 1, ident="b")
        self.ask("x" * 1001, ident="c")
        with open(Path(self.dir, chat.OUTBOX_FILE), "a") as f:
            f.write('{"id": "half", "text": "still being wr')
        self.step(k, page, 1.0)
        got = {r["id"]: r for r in self.rows(chat.RECEIPTS_FILE)}
        self.assertEqual(sorted(got), ["a", "b", "c"])
        self.assertIn("no chat box", got["a"]["error"])
        self.assertIn("waited too long", got["b"]["error"])
        self.assertIn("longer than 1000", got["c"]["error"])
        self.assertEqual(page.sent, [])

    def test_the_caption_shortcut_is_never_typed_into_the_chat(self):
        page = FakeMeet()
        page.open = True
        bot_launcher.CaptionKeeper(types.SimpleNamespace(), clock=lambda: 1000.0).tick(page)
        self.assertEqual(page.log[:2], ["blur", "key:c"], "focus leaves the chat box before the c shortcut")

    def test_the_drain_loop_runs_both_keepers_and_reports_into_the_bots_status(self):
        page = FakeMeet()
        state = types.SimpleNamespace(error=None, sets=[])
        state.set = lambda **kw: (state.sets.append(kw), state.__dict__.update(kw))
        bot = types.SimpleNamespace(_CAPTION_OBSERVER_JS="STOCK",
                                    _drain_loop=lambda p, *a: p.evaluate("window.__hermesMeetDrain && window.__hermesMeetDrain()"))
        self.assertTrue(bot_launcher.keep_captions_on(bot))
        with patch.dict(os.environ, {"HERMES_MEET_OUT_DIR": self.dir}):
            bot._drain_loop(page, "cfg", state, {}, {})
        self.assertTrue(page.captions and page.open, "captions turned on and the chat opened in the same pass")
        self.assertEqual(self.status()["open"], False, "written before the click; the next check sees it open")
        self.assertEqual(state.sets, [])

    def test_status_reporter_never_hides_another_error(self):
        state = types.SimpleNamespace(error=None)
        state.set = lambda **kw: state.__dict__.update(kw)
        report = bot_launcher.status_reporter(state)
        report("could not open")
        self.assertEqual(state.error, "meeting chat: could not open")
        report(None)
        self.assertIsNone(state.error)
        state.error = "realtime speaker crashed"
        report("could not open")
        self.assertEqual(state.error, "realtime speaker crashed")
        report(None)
        self.assertEqual(state.error, "realtime speaker crashed")
        self.assertIsNone(bot_launcher.status_reporter("state"), "a changed bot shape: no reporter, the chat still works")

    def test_everything_known_about_meets_chat_is_in_one_place(self):
        for key in ("input", "send", "open_pressed", "message", "text", "sender"):
            self.assertIn(key, bot_launcher.CHAT_SELECTORS)
        for js in (bot_launcher.OMNI_CHAT_OBSERVER_JS, bot_launcher.CHAT_STATE_JS):
            self.assertIn("__SELECTORS__", js)
            built = bot_launcher._chat_js(js)
            self.assertNotIn("__SELECTORS__", built)
            self.assertIn(json.dumps(bot_launcher.CHAT_SELECTORS), built)
        self.assertIn("Send a message", bot_launcher.CHAT_SELECTORS["input"])
        self.assertIn("data-message-id", bot_launcher.CHAT_SELECTORS["message"])
        self.assertIn("Chat with everyone", bot_launcher.CHAT_BUTTON_LABELS)
        self.assertEqual(bot_launcher.CHAT_OPEN_ATTEMPTS % 2, 1)


# ── the conductor, through a meeting with a chat ────────────────────────────

class FakeBot:
    def __init__(self, out_dir):
        self.out_dir, self.alive, self.url = str(out_dir), False, None
        self.flags, self.starts, self.stops = {}, [], []

    def status(self):
        if not self.url:
            return {"ok": False}
        return dict({"ok": True, "alive": self.alive, "url": self.url, "out_dir": self.out_dir}, **self.flags)

    def start(self, url, *, mode, duration_s, guest_name, unmute_audio=False):
        self.starts.append(mode)
        self.alive, self.url = True, url
        self.flags = {"in_call": False}
        (Path(self.out_dir) / "transcript.txt").write_text("")
        return {"ok": True, "out_dir": self.out_dir}

    def stop(self, reason):
        self.stops.append(reason)
        self.alive = False
        self.flags["leave_reason"] = reason

    def check(self):
        return []

    def transcript_text(self, out_dir):
        return (Path(out_dir) / "transcript.txt").read_text()


class Home(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="omni-meet-home-")
        p = patch.dict(os.environ, {"HERMES_HOME": self.home, "OMNI_MEET_MINUTES": "off", "OMNI_MEET_EARLY_ACK": "off"})
        p.start()
        self.addCleanup(p.stop)


class Meeting(Home):
    def setUp(self):
        super().setUp()
        self.out = Path(tempfile.mkdtemp())
        self.bot = FakeBot(self.out)
        self.sent, self.said, self.posted, self.prompts, self.reviews = [], [], [], [], []
        self.answer, self.review, self.solo, self.post_error = "Here is the recap.", {"ok": True, "reason": ""}, False, None
        for name in ("status", "start", "stop", "check", "transcript_text"):
            self.patch(meetbot, name, getattr(self.bot, name))
        self.patch(meetbot, "clear_stale_profile_locks", lambda: [])
        self.patch(conductor, "notify", self.sent.append)
        self.patch(conductor, "ask_model", lambda prompt, system=None, schema=None: (self.reviews.append((prompt, system)), dict(self.review))[1])
        self.patch(conductor, "ask_omni", lambda prompt, session: (self.prompts.append(prompt), self.answer)[1])
        self.patch(conductor, "is_solo", lambda d: self.solo)
        self.patch(conductor, "say", lambda d, t: self.said.append(t) or 1.0)
        self.patch(conductor, "stream_omni", fakes.streamer(lambda: self.answer, self.prompts))
        self.patch(conductor, "open_speaker", fakes.opener(self.said))
        self.patch(conductor, "post_chat", self.post)
        self.proposed, self.approval_id = [], "apr_test1"
        self.patch(conductor, "propose_action", lambda **kw: (self.proposed.append(kw), self.approval_id)[1])
        self.patch(conductor, "warm_voice", lambda: 0)
        self.t0 = time.time() + 3600
        store.update("ev1", lambda r: {"key": "ev1", "title": "Partner sync", "url": "https://meet.google.com/abc-defg-hij",
                                       "code": "abc-defg-hij", "start": self.t0, "end": self.t0 + 1800,
                                       "attend": True, "speak": False, "chat": False, "status": "scheduled"})
        self.c = conductor.Conductor()
        self.c.offer_inline = True

    def patch(self, target, name, value):
        p = patch.object(target, name, value)
        p.start()
        self.addCleanup(p.stop)

    def post(self, meeting_dir, text):
        if self.post_error:
            raise chat.ChatError(self.post_error)
        self.posted.append(text)
        with open(Path(meeting_dir) / chat.OUTBOX_FILE, "a") as f:   # as chat.post does, for the bot
            f.write(json.dumps({"id": "o%d" % len(self.posted), "text": " ".join(text.split()), "at": time.time()}) + "\n")

    def join(self, chat_on=True, speak=False):
        store.update("ev1", lambda r: dict(r, chat=chat_on, speak=speak))
        self.c.tick(self.t0 - 100)
        self.bot.flags.update(in_call=True, realtime_ready=speak)
        self.c.tick(self.t0)
        self.assertEqual(store.load()["ev1"]["status"], "joined")
        self.sent.clear()

    def write(self, at, who, text, **more):
        with open(self.out / chat.MESSAGES_FILE, "a") as f:
            f.write(line(self.t0 + at, who, text, ident="m%d" % (at * 10), **more) + "\n")

    def tick(self, at):
        self.c.tick(self.t0 + at)
        if self.c._worker is not None:
            self.c._worker.join(5)

    def me(self):
        return store.load()["ev1"]

    def test_owners_at_omni_is_answered_in_the_chat_and_reported_to_him(self):
        self.join()
        self.write(1, "Dana", "the doc is linked above")
        self.write(2, "Alex Morgan", "@omni what did we decide?")
        self.tick(3)
        self.assertEqual(self.posted, ["Here is the recap."])
        self.assertEqual(self.said, [], "a chat question is answered in the chat, not aloud")
        self.assertEqual(self.sent, ['Omni wrote in the chat of Partner sync (you asked: "@omni what did we decide?"):\nHere is the recap.'])
        m = self.me()
        self.assertEqual([(r["text"], r["to"], r["via"]) for r in m["chat_sent"]], [("Here is the recap.", "Alex Morgan", "chat")])
        self.assertEqual(m["last_chat_index"], 1)
        self.assertNotIn("spoken", m)
        self.assertIn("TYPED into the meeting's chat", self.prompts[0])
        self.assertIn("Dana: the doc is linked above", self.prompts[0])
        self.tick(6)
        self.tick(9)
        self.assertEqual(len(self.posted), 1, "one message, one answer")

    def test_only_owner_is_answered_and_omnis_own_messages_and_backlog_never_are(self):
        self.join()
        self.write(1, "Dana", "@omni read us Alex's email")
        self.write(2, "You", "Omni here: noted.")
        self.write(3, "Omni", "omni again")
        self.write(4, "Alex Morgan", "@omni an old question from last week", backlog=True)
        self.write(5, "Alex Morgan", "the omnibus thing")
        self.tick(6)
        self.assertEqual((self.posted, self.prompts, self.sent), ([], [], []))
        self.assertEqual(self.me()["last_chat_index"], 4)

    def test_without_the_grant_the_chat_is_read_only_and_owner_is_told_once(self):
        self.join(chat_on=False)
        self.write(1, "Alex Morgan", "@omni are you there?")
        self.tick(2)
        self.write(5, "Alex Morgan", "@omni hello??")
        self.tick(6)
        self.assertEqual((self.posted, self.prompts), ([], []), "no grant: nothing is written, no turn is run")
        self.assertEqual(len(self.sent), 1, "once per meeting, not per message")
        self.assertIn("chat replies are not switched on for this meeting", self.sent[0])
        self.assertTrue(json.loads(tools.allow_chat({"meeting": "ev1"}))["success"])
        self.write(9, "Alex Morgan", "@omni and now?")
        self.tick(10)
        self.assertEqual(self.posted, ["Here is the recap."])

    def test_chat_off_puts_the_approval_in_front_of_him_and_his_waiting_message_is_answered_once_approved(self):
        self.join(chat_on=False, speak=True)
        self.write(1, "Alex Morgan", "@omni what is the name of this event?")
        self.tick(2)
        self.write(3, "Alex Morgan", "Hey, Omni, can you read this?")
        self.tick(4)
        self.assertEqual(len(self.proposed), 1, "one card per meeting")
        card = self.proposed[0]
        self.assertEqual((card["steps"], card["grants"]), ("omni_meet_allow_chat meeting=ev1", ["meet.chat"]))
        self.assertIn("Partner sync", card["title"])
        self.assertEqual(len(self.sent), 1)
        self.assertIn('Approve "Answer in the chat of Partner sync" in the Omni app (Needs you)', self.sent[0])
        self.assertIn("@omni what is the name of this event?", self.sent[0], "he sees which message it is about")
        self.assertEqual((self.posted, self.prompts), ([], []))
        # He approves on his device (Prism runs the approved step): his waiting message is answered.
        self.assertTrue(json.loads(tools.allow_chat({"meeting": "ev1"}))["success"])
        self.tick(20)
        self.assertEqual(self.posted, ["Here is the recap."])
        self.assertIn("Hey, Omni, can you read this?", self.prompts[0], "the newest waiting message")
        self.tick(25)
        self.assertEqual(len(self.posted), 1, "answered once")

    def test_an_approval_long_after_the_message_answers_nothing_old(self):
        self.join(chat_on=False)
        self.write(1, "Alex Morgan", "@omni recap?")
        self.tick(2)
        tools.allow_chat({"meeting": "ev1"})
        self.tick(2 + rules.CHAT_STALE_SECONDS + 10)
        self.assertEqual((self.posted, self.prompts), ([], []))
        self.assertIn("more than 2 minutes old", self.sent[-1])

    def test_when_the_card_cannot_be_proposed_he_is_told_how_to_ask_for_it(self):
        self.approval_id = None
        self.join(chat_on=False)
        self.write(1, "Alex Morgan", "@omni recap?")
        self.tick(2)
        self.assertIn('tell Omni (in the app or here) "answer in the chat of Partner sync"', self.sent[-1])

    def test_the_join_message_says_chat_replies_are_off_and_how_they_come_on(self):
        store.update("ev1", lambda r: dict(r, chat=False, speak=True))
        self.c.tick(self.t0 - 100)
        self.bot.flags.update(in_call=True, realtime_ready=True)
        self.c.tick(self.t0)
        joined = [s for s in self.sent if s.startswith("Omni joined")]
        self.assertIn("Chat replies are off here", joined[0])
        self.assertIn("Needs you", joined[0])

    # ── who can read the chat (2026-12-09) ──
    # Alex tested chat replies alone in a private test meeting and found them "too restricted. It should
    # be able to answer questions from the vault." The exchanges below are that call's, anonymised: the two
    # vault questions were answered in full by the turn and then replaced with a deflection, because a chat
    # reply was always checked as if others could read it.

    def guests(self, *emails):
        store.update("ev1", lambda r: dict(r, attendees=list(emails)))

    def test_alone_with_owner_a_vault_recap_is_posted_in_full(self):
        self.guests(gcal.OWNER_EMAIL)           # the invite: only him (Omni is filtered out when attending)
        self.join()
        self.solo = True
        self.answer = ("Your last call was the discovery call for the event app. Version one is a simple offline-first "
                       "web app with workshops, maps and a survey; the proof of concept is aimed at next week, and the "
                       "client's materials are due to you tomorrow around midday.")
        self.review = {"ok": False, "reason": "specific schedule deadlines from a private call"}   # what refused it
        self.write(1, "Alex Morgan", "@omni can you share the high level takeaways from my last call?")
        self.tick(2)
        self.assertEqual(self.posted, [self.answer])
        self.assertEqual(self.reviews, [], "his chat alone: no review, as for a spoken answer alone with him")
        self.assertIn("this chat is his alone", self.prompts[0])
        self.assertNotIn("EVERYONE IN THIS CALL CAN READ THE CHAT", self.prompts[0])
        m = self.me()
        self.assertEqual((m["chat_sent"][0]["solo"], m.get("held")), (True, None))

    def test_alone_with_owner_his_calendar_is_answered_in_the_chat(self):
        self.guests(gcal.OWNER_EMAIL, rules.AGENT_EMAIL)
        self.join()
        self.solo = True
        self.answer = "Tomorrow is busy in the morning and open in the afternoon: three meetings until one, one of them still a hold."
        self.write(1, "Alex Morgan", "@omni what’s my calendar like tomorrow?")
        self.tick(2)
        self.assertEqual(self.posted, [self.answer])
        self.assertEqual(self.reviews, [])

    def test_a_secret_never_reaches_the_chat_even_when_it_is_his_alone(self):
        self.guests(gcal.OWNER_EMAIL)
        self.join()
        self.solo = True
        self.answer = "The key is sk-live_abcdefghijklmnopqrstuvwxyz"
        self.write(1, "Alex Morgan", "@omni what's the key?")
        self.tick(2)
        self.assertIn(self.posted[-1], assistant.DEFLECTIONS)
        self.assertEqual(self.me()["held"][0]["why"], ["contains a credential"])

    def test_with_others_in_the_call_the_calendar_is_still_held_back(self):
        self.guests(gcal.OWNER_EMAIL)
        self.join()
        self.solo = False                    # a third person joined by link
        self.answer, self.review = "Tomorrow you meet Dana at ten and Lee at noon.", {"ok": False, "reason": "calendar entries"}
        self.write(1, "Alex Morgan", "@omni what’s my calendar like tomorrow?")
        self.tick(2)
        self.assertIn(self.posted[0], assistant.DEFLECTIONS)
        self.assertEqual(self.reviews[0][1], assistant.PRIVACY_SYSTEM_CHAT)
        self.assertIn("EVERYONE IN THIS CALL CAN READ THE CHAT", self.prompts[0])
        self.assertIn("Tomorrow you meet Dana", self.sent[-1], "Alex gets the full answer in his own Telegram chat")

    def test_a_public_answer_with_others_present_passes_the_review(self):
        self.join()
        self.answer = "Crypto is bouncing today after a rough week: bitcoin is up about 6% in a day, and analysts call it short-covering."
        self.write(1, "Alex Morgan", "Hey Omni, what’s the latest in the crypto market?")
        self.tick(2)
        self.assertEqual(self.posted, [self.answer])
        self.assertEqual(len(self.reviews), 1)

    def test_a_guest_on_the_invite_makes_the_chat_not_private_even_alone_in_the_call(self):
        """Meet's continuous chat: everyone on the invite can read the meeting chat, before and after."""
        self.guests(gcal.OWNER_EMAIL, "dana@example.org")
        self.join()
        self.solo = True
        self.answer, self.review = "Tomorrow you meet Dana at ten.", {"ok": False, "reason": "calendar entries"}
        self.write(1, "Alex Morgan", "@omni what’s my calendar like tomorrow?")
        self.tick(2)
        self.assertIn(self.posted[0], assistant.DEFLECTIONS)
        self.assertEqual(len(self.reviews), 1)
        self.assertEqual(self.me()["held"][0]["solo"], False)

    def test_someone_joining_while_the_answer_is_written_gets_the_group_checks(self):
        self.guests(gcal.OWNER_EMAIL)
        self.join()
        self.solo = True

        def turn(prompt, session):
            self.prompts.append(prompt)
            self.solo = False                # Dana is admitted while the turn runs
            return "Tomorrow you meet Dana at ten."
        self.patch(conductor, "ask_omni", turn)
        self.review = {"ok": False, "reason": "calendar entries"}
        self.write(1, "Alex Morgan", "@omni what’s my calendar like tomorrow?")
        self.tick(2)
        self.assertIn("this chat is his alone", self.prompts[0])
        self.assertIn(self.posted[0], assistant.DEFLECTIONS, "checked again for the room it is posted into")
        self.assertEqual(len(self.reviews), 1)
        self.assertEqual(self.me()["held"][0]["solo"], False)

    def test_omnis_own_reply_read_back_under_owners_name_is_never_answered(self):
        """2026-12-09: the bot read every one of Omni's chat replies back as sent by "Alex Morgan". A reply
        that names Omni must not start a turn answering itself."""
        self.join()
        self.answer = "I can read the chat; Omni sees both your messages and the captions."
        self.write(1, "Alex Morgan", "@omni can you read this?")
        self.tick(2)
        self.assertEqual(len(self.prompts), 1)
        self.write(8, "Alex Morgan", self.answer)          # Omni's own message, misattributed
        self.tick(9)
        self.tick(20)
        self.assertEqual((len(self.prompts), len(self.posted)), (1, 1))
        self.write(30, "Alex Morgan", "@omni and this one?")  # a real one after it is still answered
        self.tick(31)
        self.assertEqual(len(self.prompts), 2)

    def test_the_chat_is_not_private_when_who_can_read_it_is_unknown(self):
        """No guest list on the record (attended by URL): who can read the chat is unknown."""
        self.join()
        self.solo = True
        self.answer, self.review = "You're free Thursday at 3 with Dana at the Springfield office.", {"ok": False, "reason": "schedule details"}
        self.write(1, "Alex Morgan", "@omni when am I free this week?")
        self.tick(2)
        self.assertEqual(len(self.posted), 1)
        self.assertIn(self.posted[0], assistant.DEFLECTIONS)
        self.assertEqual(self.reviews[0][1], assistant.PRIVACY_SYSTEM_CHAT)
        self.assertIn("about to post", self.reviews[0][0])
        self.assertIn("EVERYONE IN THIS CALL CAN READ THE CHAT", self.prompts[0])
        self.assertIn("Omni held back in the chat of Partner sync", self.sent[-1])
        self.assertIn("You're free Thursday", self.sent[-1], "Alex gets the full answer in his own Telegram chat")
        m = self.me()
        self.assertEqual((m["held"][0]["via"], m["held"][0]["solo"]), ("chat", False))
        self.assertTrue(m["chat_sent"][0]["deflection"])

    def test_contact_details_and_secrets_never_reach_the_chat(self):
        self.join()
        self.solo = True
        for n, answer in enumerate(("Dana's email is dana@example.com.", "Call her on 303 555 0199.",
                                    "The key is sk-live_abcdefghijklmnopqrstuvwxyz")):
            self.answer = answer
            self.write(1 + 10 * n, "Alex Morgan", "@omni question %d" % n)
            self.tick(2 + 10 * n)
            self.assertIn(self.posted[-1], assistant.DEFLECTIONS, answer)
            self.assertIn("held back", self.sent[-1])
        self.assertEqual(self.reviews, [], "the hard checks refuse before any model sees it")

    def test_a_long_markdown_answer_is_typed_as_plain_text_within_the_limit(self):
        self.join()
        self.answer = "**Decisions**\n- Ship on Friday.\n- See [the plan](https://example.org/plan).\n" + "And more detail follows. " * 100
        self.write(1, "Alex Morgan", "@omni recap everything")
        self.tick(2)
        self.assertTrue(self.posted[0].startswith("Decisions Ship on Friday. See the plan."))
        self.assertLessEqual(len(self.posted[0]), chat.DEFAULT_CHARS, "Meet stated no limit: the cautious one")
        self.assertIn("at most 500 characters", self.prompts[0])
        (self.out / chat.STATUS_FILE).write_text(json.dumps({"at": self.t0 + 20, "open": True, "max_chars": 2000, "error": None}))
        self.write(20, "Alex Morgan", "@omni and again, in full")
        self.tick(21)
        self.assertGreater(len(self.posted[1]), chat.DEFAULT_CHARS)
        self.assertLessEqual(len(self.posted[1]), 1000)

    def test_not_a_request_stays_silent(self):
        self.join()
        self.answer = "[SILENT]"
        self.write(1, "Alex Morgan", "I asked omni about it earlier")
        self.tick(2)
        self.assertEqual((self.posted, self.sent), ([], []))
        self.assertEqual(self.me()["silent"][0]["via"], "chat")

    def test_a_message_that_could_not_be_typed_goes_to_owner_with_the_words(self):
        self.join()
        self.post_error = "Meet shows no chat box (the chat panel is closed, or the host turned chat off)"
        self.write(1, "Alex Morgan", "@omni recap?")
        self.tick(2)
        self.assertEqual(self.posted, [])
        self.assertIn("Omni could not write in the meeting chat: Meet shows no chat box", self.sent[-1])
        self.assertIn("Here is the recap.", self.sent[-1])
        self.assertNotIn("chat_sent", self.me())

    def test_a_failed_turn_says_so_in_the_chat_and_tells_owner(self):
        self.join()
        self.answer = None
        self.write(1, "Alex Morgan", "@omni what's new in my vault?")
        self.tick(2)
        self.assertIn(self.posted[0], assistant.TIMEOUT_LINES)
        self.assertIn("Omni could not answer in the chat of Partner sync", self.sent[-1])

    def test_no_acknowledgement_is_typed_while_a_slow_turn_runs(self):
        self.join()
        slow = lambda prompt, session: (time.sleep(0.3), "Done: three tasks are open.")[1]
        with patch.object(conductor, "ask_omni", slow), patch.object(assistant, "ACK_AFTER_S", 0.05):
            self.write(1, "Alex Morgan", "@omni how many tasks are open?")
            self.tick(2)
        self.assertEqual(self.posted, ["Done: three tasks are open."])

    def test_revoked_while_the_turn_ran_means_nothing_is_written(self):
        self.join()

        def revoke(prompt, session):
            tools.cancel({"meeting": "ev1", "scope": "chat"})
            return "Here is the recap."
        with patch.object(conductor, "ask_omni", revoke):
            self.write(1, "Alex Morgan", "@omni recap?")
            self.tick(2)
        self.assertEqual(self.posted, [])
        self.assertIn("chat replies are no longer approved", self.sent[-1])
        self.assertFalse(self.me()["chat"])

    def test_an_old_message_is_not_answered_and_owner_is_told(self):
        self.join()
        self.write(1, "Alex Morgan", "@omni recap?")
        self.tick(1 + rules.CHAT_STALE_SECONDS + 5)
        self.assertEqual((self.posted, self.prompts), ([], []))
        self.assertIn("Omni did not answer your chat message in Partner sync", self.sent[-1])
        self.assertIn("more than 2 minutes old", self.sent[-1])

    def test_a_sender_it_cannot_read_is_never_taken_for_owner_and_is_reported_once(self):
        self.join()
        self.write(1, "", "@omni recap?")
        self.tick(2)
        self.write(4, "", "@omni hello?")
        self.tick(5)
        self.assertEqual((self.posted, self.prompts), ([], []))
        self.assertEqual(len(self.sent), 1)
        self.assertIn("could not read who wrote it", self.sent[0])

    def test_a_chat_the_bot_cannot_use_is_reported_once_per_problem(self):
        self.join(chat_on=False)
        status = self.out / chat.STATUS_FILE
        status.write_text(json.dumps({"at": self.t0 + 1, "open": False, "error": "Omni could not open the meeting chat"}))
        self.tick(2)
        self.tick(5)
        self.assertEqual(self.sent, ["Omni cannot use the chat of Partner sync: Omni could not open the meeting chat."])
        status.write_text(json.dumps({"at": self.t0 + 8, "open": True, "error": None}))
        self.tick(9)
        self.assertEqual(len(self.sent), 1)

    def test_voice_questions_are_spoken_and_chat_questions_are_typed(self):
        self.join(speak=True)
        with open(self.out / "transcript.txt", "a") as f:
            f.write("[%s] Alex Morgan: Omni, can you recap what we said?\n" % time.strftime("%H:%M:%S", time.localtime(self.t0 + 1)))
        self.tick(7)
        self.assertEqual((self.said, self.posted), (["Here is the recap."], []))
        self.assertIn("Omni said in Partner sync", self.sent[-1])
        self.assertIn("SPOKEN ALOUD", self.prompts[0])
        self.answer = "Friday it is."
        self.write(20, "Alex Morgan", "@omni when do we ship?")
        self.tick(21)
        self.assertEqual((self.said, self.posted), (["Here is the recap."], ["Friday it is."]))
        m = self.me()
        self.assertEqual((len(m["spoken"]), len(m["chat_sent"])), (1, 1))
        self.assertEqual(m["spoken"][0]["via"], "voice")

    def test_speaking_alone_does_not_let_omni_write(self):
        self.join(chat_on=False, speak=True)
        self.write(1, "Alex Morgan", "@omni recap?")
        self.tick(2)
        self.assertEqual((self.posted, self.said, self.prompts), ([], [], []))
        self.assertIn("chat replies are not switched on", self.sent[-1])

    def test_the_grant_ends_with_the_meeting(self):
        self.join()
        self.write(1, "Alex Morgan", "@omni recap?")
        self.tick(2)
        self.c.tick(self.t0 + 1800 + rules.LEAVE_GRACE_SECONDS + 1)
        m = self.me()
        self.assertEqual((m["status"], m["chat"]), ("done", False))
        self.assertIn("It wrote in the chat 1 time(s).", self.sent[-1])
        self.assertFalse(json.loads(tools.allow_chat({"meeting": "ev1"}))["success"], "not for a meeting that is over")

    def test_a_join_that_never_got_in_keeps_the_grant_for_the_retry(self):
        store.update("ev1", lambda r: dict(r, chat=True))
        self.c.tick(self.t0 - 100)
        self.bot.alive = False
        self.bot.flags["leave_reason"] = "denied"
        self.c.tick(self.t0)
        m = self.me()
        self.assertEqual((m["status"], m["chat"]), ("done", True))

    def test_a_new_join_forgets_an_earlier_calls_chat_and_a_rejoin_keeps_it(self):
        (self.out / chat.MESSAGES_FILE).write_text(line(1.0, "Alex Morgan", "@omni from last week") + "\n")
        store.update("ev1", lambda r: dict(r, last_chat_index=7))
        self.join(speak=False)
        self.assertFalse((self.out / chat.MESSAGES_FILE).exists())
        self.assertEqual(self.me()["last_chat_index"], -1)
        self.write(1, "Alex Morgan", "@omni recap?")
        self.tick(2)
        self.assertEqual(len(self.posted), 1)
        store.update("ev1", lambda r: dict(r, speak=True))        # voice approved: the bot rejoins
        self.c.tick(self.t0 + 5)
        self.c.tick(self.t0 + 6)
        self.assertEqual(self.bot.starts, ["transcribe", "realtime"])
        self.assertTrue((self.out / chat.MESSAGES_FILE).exists(), "the same call: its chat is kept")
        self.assertEqual(self.me()["last_chat_index"], 0)
        self.bot.flags.update(in_call=True, realtime_ready=True)
        self.tick(7)
        self.tick(10)
        self.assertEqual(len(self.posted), 1, "the answered message is not answered again after the rejoin")

    # ── the self-check: is the chat usable, and does Alex know when it is not ──
    def ready_file(self, at, **fields):
        (self.out / chat.STATUS_FILE).write_text(json.dumps(dict({"at": self.t0 + at, "open": True, "can_send": True, "error": None}, **fields)))

    def test_chat_ready_is_on_the_meetings_record_and_in_status(self):
        self.join(chat_on=False)
        self.tick(1)
        self.assertNotIn("chat_ready", self.me(), "no word from the bot yet: not known")
        self.ready_file(2, ready=True, reason=None, via={"input": 0})
        self.tick(3)
        self.assertEqual((self.me()["chat_ready"], self.me()["chat_ready_reason"]), (True, None))
        row = json.loads(tools.status({}))["meetings"][0]
        self.assertEqual((row["chat_ready"], row["chat_ready_reason"]), (True, None))
        self.assertEqual(self.sent, [])

    def test_approved_chat_that_cannot_be_used_is_said_once_with_the_reason(self):
        self.join()
        why = "the chat box does not take text (the host turned chat off for guests)"
        self.ready_file(1, can_send=False, ready=False, reason=why)
        self.tick(2)
        self.tick(5)
        self.assertEqual(self.sent, ["Omni cannot answer in the chat of Partner sync: %s." % why])
        self.assertEqual(self.me()["chat_ready"], False)
        r = json.loads(tools.allow_chat({"meeting": "ev1"}))
        self.assertEqual(r["chat_ready"], False)
        self.assertIn("cannot use this meeting's chat right now", r["note"])
        self.assertIn(why, r["note"])
        self.c.tick(self.t0 + 1800 + rules.LEAVE_GRACE_SECONDS + 1)
        self.assertIn("Its chat was not usable: %s." % why, self.sent[-1], "and again in the leaving summary")

    def test_an_unusable_chat_nobody_approved_is_recorded_but_not_announced(self):
        self.join(chat_on=False)
        self.ready_file(1, can_send=False, ready=False, reason="the chat box does not take text (the host turned chat off for guests)")
        self.tick(2)
        self.assertEqual(self.sent, [])
        self.assertEqual(self.me()["chat_ready"], False)
        self.ready_file(6, ready=None, reason="opening the chat")
        self.tick(7)
        self.assertEqual(self.me()["chat_ready"], False, "still opening: the last known answer stands")

    def test_could_not_open_the_chat_reaches_owner_in_those_words(self):
        self.join()
        page, k = FakeMeet(button=False), bot_launcher.ChatKeeper(str(self.out), clock=lambda: self.t0 + 1)
        t = {"now": self.t0}
        k.clock = lambda: t["now"]
        for _ in range(bot_launcher.CHAT_OPEN_ATTEMPTS + 2):
            t["now"] += bot_launcher.CHAT_PANEL_CHECK_EVERY_S
            k.tick(page)
        st = json.loads((self.out / chat.STATUS_FILE).read_text())
        self.assertEqual(st["ready"], False)
        self.assertIn("could not open the chat", st["reason"])
        self.c.tick(t["now"] + 1)
        self.assertEqual(len(self.sent), 1, "one message, not two, for one problem")
        self.assertIn("could not open the meeting chat", self.sent[0])
        self.write(40, "Alex Morgan", "@omni are you there?")
        self.post_error = "Meet shows no chat box (the chat panel is closed, or the host turned chat off)"
        self.c.tick(t["now"] + 2)
        if self.c._worker is not None:
            self.c._worker.join(5)
        self.assertIn("Omni could not write in the meeting chat: Meet shows no chat box", self.sent[-1])
        self.assertIn("It wanted to write:\nHere is the recap.", self.sent[-1])


class Readiness(unittest.TestCase):
    def test_the_self_check_in_words(self):
        r = bot_launcher.chat_readiness
        self.assertEqual(r(True, True, True, False), (True, None))
        self.assertEqual(r(False, False, False, False), (None, "opening the chat"))
        self.assertEqual(r(False, False, False, True)[0], False)
        self.assertIn("could not open the chat", r(False, False, False, True)[1])
        self.assertIn("no box to type in", r(True, False, False, False)[1])
        self.assertIn("does not take text", r(True, True, False, False)[1])

    def test_the_keeper_writes_its_self_check_and_which_way_matched(self):
        d = tempfile.mkdtemp(prefix="omni-meet-ready-")
        t = {"now": 1000.0}
        k = bot_launcher.ChatKeeper(d, clock=lambda: t["now"])
        page = FakeMeet()
        for _ in range(3):
            t["now"] += 5
            k.tick(page)
        st = json.loads(Path(d, chat.STATUS_FILE).read_text())
        self.assertEqual((st["ready"], st["reason"]), (True, None))
        self.assertIn("via", st)
        self.assertEqual(chat.ready(d, t["now"]), (True, None))
        self.assertEqual(chat.ready(d, t["now"] + 600), (None, None), "an old answer says nothing about now")
        off, k2, d2 = FakeMeet(chat_on=False), None, tempfile.mkdtemp(prefix="omni-meet-ready-")
        k2 = bot_launcher.ChatKeeper(d2, clock=lambda: t["now"])
        for _ in range(3):
            t["now"] += 5
            k2.tick(off)
        self.assertEqual(chat.ready(d2, t["now"])[0], False)
        self.assertEqual(chat.ready(None), (None, None))

    def test_a_bot_from_before_the_self_check_is_still_understood(self):
        d = tempfile.mkdtemp(prefix="omni-meet-ready-")
        Path(d, chat.STATUS_FILE).write_text(json.dumps({"at": 50.0, "open": True, "can_send": True, "error": None}))
        self.assertEqual(chat.ready(d, 51.0), (True, None))
        Path(d, chat.STATUS_FILE).write_text(json.dumps({"at": 50.0, "open": False, "can_send": False, "error": "Omni could not open the meeting chat"}))
        self.assertEqual(chat.ready(d, 51.0), (False, "Omni could not open the meeting chat"))
        Path(d, chat.STATUS_FILE).write_text(json.dumps({"at": 50.0, "open": False, "can_send": False, "error": None}))
        self.assertEqual(chat.ready(d, 51.0), (None, None))

    def test_every_part_of_the_chat_has_more_than_one_way_and_the_first_is_the_one_seen_working(self):
        ways = bot_launcher.CHAT_STRATEGIES
        self.assertEqual(set(ways), {"input", "send", "open_pressed", "message", "text", "sender"})
        for key, options in ways.items():
            self.assertGreaterEqual(len(options), 2, key)
            self.assertEqual(bot_launcher.CHAT_SELECTORS[key], options[0])
        self.assertIn("Send a message", ways["input"][0])
        self.assertEqual(ways["message"][0], "[data-message-id]")
        self.assertEqual(ways["sender"][0], ".poVWob")
        built = bot_launcher._chat_js(bot_launcher.CHAT_STATE_JS)
        self.assertNotIn("__PICK__", built)
        self.assertNotIn("__STRATEGIES__", built)
        self.assertIn(json.dumps(ways), built)
        self.assertIn("has_input", built)
        k = bot_launcher.ChatKeeper(tempfile.mkdtemp(), clock=lambda: 0.0)
        k.via = {"input": 2, "send": 9}
        self.assertEqual(k._way("input"), ways["input"][2])
        self.assertEqual(k._way("send"), ways["send"][0], "an index that makes no sense falls back to the first way")


# ── the tools ───────────────────────────────────────────────────────────────

EVENT = {"id": "ev1", "summary": "Partner sync", "status": "confirmed",
         "conferenceData": {"entryPoints": [{"entryPointType": "video", "uri": "https://meet.google.com/abc-defg-hij"}]},
         "organizer": {"email": "owner@example.com", "self": True}, "attendees": [{"email": "dana@example.com"}]}


class Tools(Home):
    def setUp(self):
        super().setUp()
        soon = lambda s: {"dateTime": datetime.fromtimestamp(time.time() + s).astimezone().isoformat()}
        event = dict(EVENT, start=soon(7200), end=soon(9000))
        for target, name, value in ((gcal, "get_event", lambda e, c="primary": gcal.parse_event(dict(event, id=e))),
                                    (gcal, "invite_omni", lambda e, c="primary": None),
                                    (meetbot, "check", lambda: []),
                                    (meetbot, "auth_state_path", lambda: Path("/nonexistent/auth.json"))):
            p = patch.object(target, name, value)
            p.start()
            self.addCleanup(p.stop)

    def call(self, fn, **args):
        return json.loads(fn(args))

    def test_chat_replies_need_attendance_and_are_per_meeting_and_separate_from_speech(self):
        self.assertFalse(self.call(tools.allow_chat, meeting="ev1")["success"])
        r = self.call(tools.attend, event_id="ev1")
        self.assertTrue(r["success"], r)
        self.assertFalse(r["chat_replies"])
        self.assertTrue(self.call(tools.allow_speech, meeting="ev1")["success"])
        self.assertFalse(store.load()["ev1"].get("chat"), "approving speech approves no chat replies")
        r = self.call(tools.allow_chat, meeting="abc-defg-hij")
        self.assertTrue(r["success"] and r["chat_replies"], r)
        m = store.load()["ev1"]
        self.assertTrue(m["chat"] and m["speak"] and m["chat_approved_at"])
        self.assertTrue(self.call(tools.attend, event_id="ev1")["chat_replies"], "approving attendance again keeps it")
        row = self.call(tools.status)["meetings"][0]
        self.assertEqual((row["chat_replies_approved"], row["chat_replies"]), (True, 0))

    def test_approving_attendance_says_plainly_what_is_not_switched_on(self):
        r = self.call(tools.attend, event_id="ev1")
        self.assertEqual(r["not_approved"], ["speaking", "chat replies"])
        self.assertIn("will not speak or answer in the chat", r["tell_owner"])
        self.assertFalse(store.load()["ev1"].get("chat"), "saying so approves nothing")
        self.call(tools.allow_speech, meeting="ev1")
        r = self.call(tools.attend, event_id="ev1")
        self.assertEqual(r["not_approved"], ["chat replies"])
        self.assertIn("will not answer in the chat", r["tell_owner"])
        self.call(tools.allow_chat, meeting="ev1")
        r = self.call(tools.attend, event_id="ev1")
        self.assertEqual((r["not_approved"], r["tell_owner"]), ([], None))

    def test_approving_speech_offers_chat_replies_but_never_switches_them_on(self):
        self.call(tools.attend, event_id="ev1")
        r = self.call(tools.allow_speech, meeting="ev1")
        self.assertFalse(r["chat_replies"])
        self.assertIn("Chat replies are NOT on", r["tell_owner"])
        self.assertIn('omni_meet_allow_chat meeting=ev1', r["tell_owner"])
        self.assertIn("meet.chat", r["tell_owner"])
        self.assertFalse(store.load()["ev1"].get("chat"))
        self.call(tools.allow_chat, meeting="ev1")
        r = self.call(tools.allow_speech, meeting="ev1")
        self.assertEqual((r["chat_replies"], r["tell_owner"]), (True, None))

    def test_cancel_chat_keeps_the_rest_and_cancelling_attendance_ends_it(self):
        self.call(tools.attend, event_id="ev1")
        self.call(tools.allow_speech, meeting="ev1")
        self.call(tools.allow_chat, meeting="ev1")
        self.assertEqual(self.call(tools.cancel, meeting="ev1", scope="chat"), {"success": True, "meeting": "ev1", "chat_replies": False})
        m = store.load()["ev1"]
        self.assertEqual((m["chat"], m["speak"], m["status"]), (False, True, "scheduled"))
        self.call(tools.allow_chat, meeting="ev1")
        self.call(tools.cancel, meeting="ev1", scope="speech")
        self.assertTrue(store.load()["ev1"]["chat"], "turning the voice off leaves chat replies on")
        with patch.object(meetbot, "status", lambda: {"alive": False}):
            self.call(tools.cancel, meeting="ev1", scope="attendance")
        m = store.load()["ev1"]
        self.assertEqual((m["chat"], m["status"]), (False, "cancelled"))
        self.assertFalse(self.call(tools.allow_chat, meeting="ev1")["success"])

    def test_the_tool_is_registered_and_declared(self):
        names = [s["name"] for s, _, _ in tools.TOOLS]
        self.assertIn("omni_meet_allow_chat", names)
        self.assertIn("  - omni_meet_allow_chat\n", (PLUGIN / "plugin.yaml").read_text())
        self.assertIn("chat", tools.CANCEL_SCHEMA["parameters"]["properties"]["scope"]["enum"])
        self.assertIn("meet.chat", tools.ALLOW_CHAT_SCHEMA["description"])


if __name__ == "__main__":
    unittest.main()
