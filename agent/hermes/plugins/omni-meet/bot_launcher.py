"""The meeting bot's entry point when Omni starts it — run as a script in the bot's own process.

It disables the stock bot's conversational voice (google_meet's RealtimeSession, which sends text to
OpenAI's Realtime model and plays the model's REPLY), then runs the stock bot unchanged:

* ``connect`` opens nothing: no OpenAI connection, no key needed (the parent passes a placeholder
  so the bot's "has a key" check sets up the audio bridge), and nothing leaves the machine;
* ``speak`` refuses: the bot's own say-queue can never produce audio;
* ``cancel_response`` / ``close`` do nothing.

The bot still tails ``speaker.pcm`` into its virtual microphone; Omni's speech module is the only
writer of that file. It also reads the meeting chat and types the replies the conductor hands it
(``ChatKeeper`` below). If google_meet's shape changed so the patch cannot be applied, the bot is run
listen-only (``HERMES_MEET_MODE=transcribe``: Chrome's silent fake microphone) — speaking fails
closed, listening still works.
"""

from __future__ import annotations

import os
import runpy
import sys

REQUIRED = ("connect", "speak", "cancel_response", "close")

#: Kept in step with meetbot.CATALOG_PACKAGE (a test checks). From Hermes 1.0 Google Meet is the catalog plugin
#: google-meet: the parent passes its folder as our first argument, and we mount it under this package name the
#: way the plugin's own bootstrap does (its ``__init__`` is not run). No argument: core's plugins.google_meet.
CATALOG_PACKAGE = "google_meet_plugin"


def bot_package(argv) -> str:
    """The package to import the bot from, mounting the catalog plugin's folder when one is given."""
    if len(argv) > 1 and os.path.isfile(os.path.join(argv[1], "meet_bot.py")):
        import types
        pkg = types.ModuleType(CATALOG_PACKAGE)
        pkg.__path__ = [argv[1]]
        sys.modules[CATALOG_PACKAGE] = pkg
        return CATALOG_PACKAGE
    return "plugins.google_meet"

#: Kept in step with googleauth.CHROME / googleauth.user_agent (a test checks): this file runs as a bare
#: script (``python -P bot_launcher.py``), outside the plugin package, so it cannot import them.
CHROME_APP = "/Applications/Google Chrome.app"
CHROME = CHROME_APP + "/Contents/MacOS/Google Chrome"


def chrome_user_agent(app: str = CHROME_APP):
    import plistlib
    import re
    try:
        with open(app + "/Contents/Info.plist", "rb") as f:
            version = str(plistlib.load(f).get("CFBundleShortVersionString") or "")
    except Exception:  # noqa: BLE001
        return None
    m = re.match(r"^(\d+)\.", version)
    if not m:
        return None
    return ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) "
            "Chrome/%s.0.0.0 Safari/537.36" % m.group(1))


def use_installed_chrome(bot, chrome: str = CHROME) -> bool:
    """Run the bot in installed Google Chrome, presenting as that Chrome on this Mac.

    Omni's Google session was created in this Chrome (googleauth); presenting the same session from the
    stock bot's Chromium with a made-up Linux user agent is what Google treats as a stolen cookie. Off
    when Chrome is missing or the bot's shape changed — the stock browser is used then."""
    ua = chrome_user_agent()
    if not (os.path.isfile(chrome) and os.access(chrome, os.X_OK) and ua):
        return False
    if not callable(getattr(bot, "chromium_executable", None)) or not isinstance(getattr(bot, "_CONTEXT_ARGS", None), dict):
        return False
    bot.chromium_executable = lambda *a, **k: chrome
    bot._CONTEXT_ARGS = dict(bot._CONTEXT_ARGS, user_agent=ua)
    return True


def disable_conversational_voice(module) -> bool:
    cls = getattr(module, "RealtimeSession", None)
    if cls is None or not all(callable(getattr(cls, name, None)) for name in REQUIRED):
        return False

    def connect(self):
        self._ws = None

    def speak(self, text, timeout=30.0):
        return {"ok": False, "error": "omni-meet: the bot does not speak; Omni's approved speech path does"}

    def cancel_response(self):
        return False

    def close(self):
        self._ws = None

    cls.connect, cls.speak, cls.cancel_response, cls.close = connect, speak, cancel_response, close
    cls.__omni_meet_local__ = True
    return True


# ── camera: Omni never shows video ──────────────────────────────────────────
#
# The stock bot launches Chrome with --use-fake-device-for-media-stream, whose camera is Chrome's moving
# green test pattern — what meeting guests saw on 2026-11-13. Two layers, either is enough:
#   1. before joining, press Meet's "Turn off camera" (pre-join screen);
#   2. the fake camera itself shows one black frame (--use-file-for-fake-video-capture), so even a missed
#      click shows nothing.

CAMERA_OFF_LABELS = ("Turn off camera", "Turn off video")
CAMERA_IS_OFF_LABELS = ("Turn on camera", "Turn on video")


def black_video(path: str, width: int = 320, height: int = 180) -> str:
    """One black frame as Y4M (4:2:0): Chrome loops it as the fake camera."""
    with open(path, "wb") as f:
        f.write(b"YUV4MPEG2 W%d H%d F1:1 Ip A1:1 C420jpeg\nFRAME\n" % (width, height))
        f.write(bytes([16]) * (width * height) + bytes([128]) * (2 * (width // 2) * (height // 2)))
    return path


def _label_button(page, labels):
    for label in labels:
        try:
            loc = page.locator('[role="button"][aria-label*="%s" i], button[aria-label*="%s" i]' % (label, label)).first
            if loc.count() and loc.is_visible():
                return loc
        except Exception:  # noqa: BLE001
            continue
    return None


def camera_off(page, timeout: float = 15.0, sleep=None) -> bool:
    """Press "Turn off camera" on the pre-join screen; True once Meet shows the camera as off."""
    import time
    sleep = sleep or time.sleep
    deadline = time.time() + timeout
    while time.time() < deadline:
        if _label_button(page, CAMERA_IS_OFF_LABELS) is not None:
            return True
        btn = _label_button(page, CAMERA_OFF_LABELS)
        if btn is not None:
            try:
                btn.click(timeout=3_000)
            except Exception:  # noqa: BLE001
                pass
        sleep(0.5)
    return _label_button(page, CAMERA_IS_OFF_LABELS) is not None


def keep_camera_off(bot) -> bool:
    """Run camera_off before the bot's own join; refuse (False) if the bot's shape changed."""
    original = getattr(bot, "_join", None)
    if not callable(original):
        return False

    def _join(page, cfg, state, *args, **kwargs):
        off = camera_off(page)
        sys.stderr.write("omni-meet: camera %s before joining\n" % ("off" if off else "NOT confirmed off (black frame only)"))
        return original(page, cfg, state, *args, **kwargs)
    bot._join = _join
    return True


#: Kept in step with googleauth.PROFILE_NAME / PROFILE_DROP_DEFAULTS (a test checks).
PROFILE_NAME = "omni-chrome-profile"
PROFILE_DROP_DEFAULTS = ["--use-mock-keychain", "--enable-automation"]


def profile_for(auth_state: str):
    """Omni's live Chrome profile beside the bot's auth path, when the parent said Omni is signed in
    (it passes HERMES_MEET_AUTH_STATE only then) and the profile exists."""
    if not auth_state:
        return None
    prof = os.path.join(os.path.dirname(auth_state), PROFILE_NAME)
    return prof if os.path.isdir(prof) else None


class _ProfileBrowser:
    """Stands in for the Browser the stock bot launches: its one context IS Omni's profile.

    The bot calls ``browser.new_context(**context_args)`` (viewport, user agent, permissions and a
    ``storage_state`` path); a persistent profile has its own cookies, so storage_state is ignored —
    there is no cookie copy to replay (googleauth, lesson 2)."""

    def __init__(self, ctx):
        self._ctx = ctx
        self._closed = False

    def new_context(self, **kwargs):
        perms = kwargs.get("permissions")
        if perms:
            try:
                self._ctx.grant_permissions(list(perms), origin="https://meet.google.com")
            except Exception:  # noqa: BLE001
                pass
        return self._ctx

    def close(self):
        if not self._closed:
            self._closed = True
            try:
                self._ctx.close()
            except Exception:  # noqa: BLE001 — the bot closes the context first
                pass


#: Opt-in (meeting-assistant spec, P0 spike S2): Playwright adds ``--mute-audio`` to every headless launch,
#: so the call is silent on the agent host and a recorder (Minutes) captures nothing. Off by default: with the
#: agent host's default output on BlackHole 2ch — Omni's microphone when speaking — unmuted call audio could
#: loop back into the call. Only ``1`` turns it on.
UNMUTE_ENV = "OMNI_MEET_UNMUTE_AUDIO"


def audio_unmuted(env=None) -> bool:
    return (os.environ if env is None else env).get(UNMUTE_ENV, "").strip() == "1"


def drop_defaults(base, env=None) -> list:
    """Playwright default flags to remove from a launch: ``base`` plus ``--mute-audio`` when unmuted."""
    drop = list(base)
    if audio_unmuted(env) and "--mute-audio" not in drop:
        drop.append("--mute-audio")
    return drop


def patch_launch(out_dir: str, profile=None, user_agent=None) -> bool:
    """Every Chromium launch in this process: a black frame as the fake camera, and — when Omni is signed
    in — the launch opens Omni's live profile instead of a fresh browser."""
    try:
        import playwright.sync_api as api
    except Exception:  # noqa: BLE001
        return False
    real = api.sync_playwright
    video = black_video(os.path.join(out_dir, "omni-black.y4m"))

    class _Manager:
        def __init__(self):
            self._cm = real()

        def __enter__(self):
            pw = self._cm.__enter__()
            launch = pw.chromium.launch

            def launch_omni(*args, **kwargs):
                kwargs["args"] = list(kwargs.get("args") or []) + ["--use-file-for-fake-video-capture=%s" % video]
                if not profile:
                    if audio_unmuted():
                        kwargs["ignore_default_args"] = drop_defaults(kwargs.get("ignore_default_args") or [])
                    return launch(*args, **kwargs)
                kwargs.pop("channel", None)
                ctx = pw.chromium.launch_persistent_context(
                    profile, executable_path=kwargs.get("executable_path"), headless=kwargs.get("headless", True),
                    args=kwargs["args"], ignore_default_args=drop_defaults(PROFILE_DROP_DEFAULTS),
                    viewport={"width": 1280, "height": 800}, user_agent=user_agent)
                return _ProfileBrowser(ctx)
            pw.chromium.launch = launch_omni
            return pw

        def __exit__(self, *exc):
            return self._cm.__exit__(*exc)

    api.sync_playwright = _Manager
    return True


# ── captions: the bot can only hear what Meet captions ON ITS OWN PAGE ─────
#
# The stock bot dispatches one synthetic "c" keydown right after clicking join (often before it is
# admitted); Meet ignores untrusted key events and nothing retries — on 2026-11-13 Omni sat in a call for
# 43 minutes with 0 caption lines. While in the call, this keeps captions on with a real click (or a real
# keypress) and re-installs the bot's caption observer if the page lost it.

#: Meet's captions as rendered on 2026-11-13 (seen by a probe on the agent host):
#:   <div role="region" aria-label="Captions">            the panel
#:     <div class="nMcdL">                                one block per speaker turn
#:       <div class="KcIKyf"><span class="NWpY1d">Name</span></div>
#:       <div class="ygicle">the whole turn, growing as they speak, re-punctuated as Meet revises it</div>
#: The stock observer looks for rows marked jsname="dsyhDe" — now the wrapper AROUND the panel — finds
#: none, and records the panel's last line ("Jump to bottom") with no speaker. This one reads the blocks
#: and emits each finished sentence once: finished = followed by more text, or the block quiet for 1.5 s
#: (2 s until 2026-12-08; every half second of it is a half second before Omni starts to answer).
#: Sentences are de-duplicated ignoring case and punctuation, so Meet re-punctuating "Omni, can you
#: hear me?" as "Omni. Can you hear me?" never looks like a second question.
OMNI_CAPTION_OBSERVER_JS = r"""
(() => {
  if (window.__hermesMeetInstalled) return;
  window.__hermesMeetInstalled = true;
  window.__hermesMeetQueue = window.__hermesMeetQueue || [];
  const STABLE_MS = 1500, RECENT = 4;
  const state = new WeakMap();
  const region = () => document.querySelector('[role="region"][aria-label="Captions"], [role="region"][aria-label*="aption" i]');
  const norm = (s) => s.toLowerCase().replace(/[^\p{L}\p{N}\s]/gu, ' ').replace(/\s+/g, ' ').trim();
  function blocks(r) {
    const b = [...r.querySelectorAll('div.nMcdL')];
    return b.length ? b : [...r.children].filter((c) => !c.querySelector('button') && (c.innerText || '').trim());
  }
  function parts(b) {
    const spk = b.querySelector('.NWpY1d, .KcIKyf');
    let txt = b.querySelector('.ygicle, .VbkSUe');
    if (!txt) {   // layout drift: the longest text-bearing descendant that is not the name
      let best = null;
      for (const d of b.querySelectorAll('div, span')) {
        if (spk && (d === spk || spk.contains(d) || d.contains(spk))) continue;
        if (!best || (d.innerText || '').length > (best.innerText || '').length) best = d;
      }
      txt = best;
    }
    return [(spk ? spk.innerText : '').trim(), (txt ? txt.innerText : '').trim()];
  }
  function scan() {
    const r = region();
    if (!r) return;
    const now = Date.now();
    for (const b of blocks(r)) {
      const [speaker, text] = parts(b);
      if (!text) continue;
      let st = state.get(b);
      if (!st) { st = { sent: new Set(), last: '', at: now }; state.set(b, st); }
      if (text !== st.last) { st.last = text; st.at = now; }
      const stable = now - st.at >= STABLE_MS;
      const done = (text.match(/[^.?!]*[.?!]+/g) || []).map((x) => x.trim()).filter(Boolean);
      const rest = text.slice((text.match(/^(?:[^.?!]*[.?!]+)*/) || [''])[0].length).trim();
      let ready = (rest || stable) ? done.slice() : done.slice(0, -1);
      if (stable && rest) ready.push(rest);
      ready = ready.slice(-RECENT);
      for (const sentence of ready) {
        const key = norm(sentence);
        if (!key || st.sent.has(key)) continue;
        st.sent.add(key);
        window.__hermesMeetQueue.push({ ts: now, speaker, text: sentence });
      }
    }
  }
  setInterval(scan, 500);
  window.__hermesMeetDrain = () => { const out = window.__hermesMeetQueue.slice(); window.__hermesMeetQueue = []; return out; };
  // Who is talking right now: per speaker, how long their captions have been still and whether any of
  // their words have not been emitted yet. Scans first, so "nothing unsent" is true for the drain that follows.
  window.__omniCaptionLive = () => {
    scan();
    const out = {};
    const r = region();
    if (!r) return out;
    const now = Date.now();
    for (const b of blocks(r)) {
      const [speaker, text] = parts(b);
      const st = state.get(b);
      if (!speaker || !text || !st) continue;
      const done = (text.match(/[^.?!]*[.?!]+/g) || []).map((x) => x.trim()).filter(Boolean);
      const rest = text.slice((text.match(/^(?:[^.?!]*[.?!]+)*/) || [''])[0].length).trim();
      const all = (rest ? done.concat([rest]) : done).slice(-RECENT);
      const unsent = all.some((x) => { const k = norm(x); return k && !st.sent.has(k); });
      const idle = now - st.at;
      const prev = out[speaker];
      out[speaker] = { idle_ms: prev ? Math.min(prev.idle_ms, idle) : idle, unsent: unsent || !!(prev && prev.unsent) };
    }
    return out;
  };
})();
"""
#: The conductor reads this beside the transcript to know when a speaker has finished (rules.QUIET_SECONDS).
CAPTION_LIVE_FILE = "omni-live.json"
CAPTION_LIVE_JS = "window.__omniCaptionLive ? window.__omniCaptionLive() : null"

CAPTION_CHECK_EVERY_S = 5.0
CAPTION_BUTTON_LABELS = ("Captions and translation", "Turn on captions", "Captions")


def in_call(page) -> bool:
    try:
        return bool(page.locator('button[aria-label*="eave call" i]').count())
    except Exception:  # noqa: BLE001
        return False


def blur(page) -> None:
    """Take the keyboard out of whatever holds it (the chat box, once the chat panel is open), so a
    shortcut key is a shortcut and never text in the meeting chat."""
    try:
        page.evaluate("document.activeElement && document.activeElement.blur && document.activeElement.blur()")
    except Exception:  # noqa: BLE001
        pass


class CaptionKeeper:
    def __init__(self, bot, clock=None):
        import time
        self.bot = bot
        self.clock = clock or time.time
        self.last = 0.0
        self.attempts = 0
        self.on = False

    def in_call(self, page) -> bool:
        return in_call(page)

    def captions_on(self, page) -> bool:
        try:
            return bool(page.evaluate(
                "!!(document.querySelector('[role=\"region\"][aria-label=\"Captions\"]') || "
                "[...document.querySelectorAll('button[aria-pressed=\"true\"]')].some(b => /caption/i.test(b.getAttribute('aria-label') || '')))"))
        except Exception:  # noqa: BLE001
            return False

    def write_live(self, page) -> None:
        """Every drain (about once a second): who is talking right now, for the conductor's endpointing.
        Written just BEFORE the bot drains the caption queue, so a speaker shown here with nothing unsent
        has all their words in the transcript a moment later."""
        out_dir = os.environ.get("HERMES_MEET_OUT_DIR")
        if not out_dir or not self.on:
            return
        try:
            seen = page.evaluate(CAPTION_LIVE_JS)
        except Exception:  # noqa: BLE001
            return
        if not isinstance(seen, dict):
            return
        speakers = {}
        for name, v in seen.items():
            if isinstance(name, str) and isinstance(v, dict) and isinstance(v.get("idle_ms"), (int, float)):
                speakers[name.strip()] = {"idle_ms": int(v["idle_ms"]), "unsent": bool(v.get("unsent"))}
        try:
            import json
            import time
            tmp = os.path.join(out_dir, ".omni-live.tmp")
            with open(tmp, "w") as f:
                json.dump({"at": time.time(), "speakers": speakers}, f)
            os.replace(tmp, os.path.join(out_dir, CAPTION_LIVE_FILE))
        except Exception:  # noqa: BLE001
            pass

    def tick(self, page) -> None:
        self.write_live(page)
        now = self.clock()
        if now - self.last < CAPTION_CHECK_EVERY_S:
            return
        self.last = now
        if not self.in_call(page):
            return
        if self.captions_on(page):
            if not self.on:
                self.on = True
                sys.stderr.write("omni-meet: captions on\n")
        else:
            self.on = False
            self.attempts += 1
            # Meet's "c" shortcut toggles captions (proved on the agent host); the button is the fallback.
            # Only ever pressed while captions are OFF, so it can never toggle them off.
            how = "key c"
            blur(page)
            try:
                if self.attempts % 2:
                    page.keyboard.press("c")
                else:
                    btn = _label_button(page, CAPTION_BUTTON_LABELS)
                    if btn is not None:
                        btn.click(timeout=3_000)
                        how = "button"
                    else:
                        page.keyboard.press("c")
            except Exception:  # noqa: BLE001
                pass
            if self.attempts in (1, 5, 20):
                sys.stderr.write("omni-meet: turning captions on (attempt %d, %s)\n" % (self.attempts, how))
        try:
            if not page.evaluate("!!window.__hermesMeetInstalled"):
                page.evaluate(OMNI_CAPTION_OBSERVER_JS)
        except Exception:  # noqa: BLE001
            pass
        self.write_presence(page)

    def write_presence(self, page) -> None:
        """How many people are in the call (Omni included), for the conductor: Omni may say anything only
        when it is just the owner and Omni. Unknown is written as null, which the conductor treats as
        "others present"."""
        out_dir = os.environ.get("HERMES_MEET_OUT_DIR")
        if not out_dir:
            return
        try:
            seen = page.evaluate(PRESENCE_JS)
        except Exception:  # noqa: BLE001
            seen = None
        count = presence_count(seen)
        try:
            import json
            import time
            tmp = os.path.join(out_dir, ".omni-presence.tmp")
            with open(tmp, "w") as f:
                json.dump({"count": count, "at": time.time(), "seen": seen}, f)
            os.replace(tmp, os.path.join(out_dir, "omni-presence.json"))
        except Exception:  # noqa: BLE001
            pass


#: Two independent readings of who is in the call: the participant tiles (one data-participant-id each)
#: and the number on the People button. presence_count trusts them only when they agree, or when only
#: one is readable.
PRESENCE_JS = r"""(() => {
  const ids = new Set([...document.querySelectorAll('[data-participant-id]')].map(e => e.getAttribute('data-participant-id')).filter(Boolean));
  let badge = null;
  for (const b of document.querySelectorAll('button[aria-label], [role="button"][aria-label]')) {
    const label = b.getAttribute('aria-label') || '';
    if (!/people|everyone|participant/i.test(label)) continue;
    const m = (label + ' ' + (b.innerText || '')).match(/\b(\d{1,3})\b/);
    if (m) { badge = parseInt(m[1], 10); break; }
  }
  return { tiles: ids.size, badge };
})()"""


def presence_count(seen) -> "int | None":
    if not isinstance(seen, dict):
        return None
    tiles = seen.get("tiles") if isinstance(seen.get("tiles"), int) and seen.get("tiles") > 0 else None
    badge = seen.get("badge") if isinstance(seen.get("badge"), int) and seen.get("badge") > 0 else None
    if tiles and badge:
        return tiles if tiles == badge else None   # disagree: unknown (treated as not alone)
    return tiles or badge


# ── the meeting chat: read it, and type the replies the conductor hands over ─
#
# Phase 5 of docs/omni/meeting-assistant-spec.md. The chat panel is opened once Omni is in the call and
# kept open (so the messages are in the page to be read); an observer reads every message once; the
# conductor's replies arrive as lines in chat-outbox.jsonl and are typed into the chat box.
#
# WHAT IS KNOWN FROM A LIVE CALL (2026-12-07, a private test meeting): the bot opened the panel ("chat
# panel open" in bot.log), found the chat box by its "Send a message" label and read its maxlength (4000),
# and read a message with Meet's own id (``spaces/…/messages/…``) and its sender's name. So the first
# entry of ``input``, ``message`` and ``sender`` below is confirmed. Whether ``text``, ``send`` and
# ``open_pressed`` matched is not known (reading works without them). TYPING a reply has still not been
# seen in a live call.
#
# Meet renames things without notice, so each part of the chat is looked for in several ways, in order
# (CHAT_STRATEGIES): the first that matches anything wins, and omni-chat.json says which one did
# (``via``). When none does, the keeper says so in omni-chat.json (``ready: false`` and a ``reason``) and
# the bot's status.json, and the conductor tells the owner — it never fails silently. A probe like
# ~/omni-e2e/capprobe5.py with the chat open shows the real structure.

#: Kept in step with chat.py (a test checks): this file runs as a bare script and cannot import it.
CHAT_MESSAGES_FILE = "chat.jsonl"
CHAT_OUTBOX_FILE = "chat-outbox.jsonl"
CHAT_RECEIPTS_FILE = "chat-receipts.jsonl"
CHAT_STATUS_FILE = "omni-chat.json"
CHAT_MAX_CHARS = 1000

CHAT_PANEL_CHECK_EVERY_S = 5.0
#: An outbox line older than this is refused, not typed: the conductor has given up on it by then.
CHAT_OUTBOX_MAX_AGE_S = 15.0
#: Clicks on the chat button before giving up (and saying so). Odd on purpose: if the panel opens but
#: this code cannot see that it did, the last click still leaves it open.
CHAT_OPEN_ATTEMPTS = 3
#: Ticks in a row that must fail before the reader is reported broken (one bad tick is a page hiccup).
CHAT_FAILED_TICKS = 3

#: The toolbar button that opens the chat, by accessible label, most specific first.
CHAT_BUTTON_LABELS = ("Chat with everyone", "Open chat", "Show chat", "Chat")
#: Every way each part of the chat is looked for, in order. Entry 0 is the one seen working.
CHAT_STRATEGIES = {
    # The chat box. Present = the panel is open; enabled = Omni may write (the host can turn chat off).
    "input": [
        'textarea[aria-label*="Send a message" i], [contenteditable="true"][aria-label*="Send a message" i]',
        'textarea[aria-label*="message" i], [role="textbox"][aria-label*="message" i], '
        '[contenteditable="true"][aria-label*="message" i]',
        'textarea[placeholder*="message" i], [contenteditable="true"][data-placeholder*="message" i]',
        '[role="complementary"] textarea, aside textarea, [data-panel-id] textarea',
    ],
    "send": [
        'button[aria-label*="Send a message" i]',
        'button[aria-label^="Send" i], [role="button"][aria-label^="Send" i]',
    ],
    # The toolbar button while the panel is open.
    "open_pressed": [
        'button[aria-label*="Chat with everyone" i][aria-pressed="true"]',
        'button[aria-label*="chat" i][aria-pressed="true"], [role="button"][aria-label*="chat" i][aria-pressed="true"]',
        'button[aria-label*="chat" i][aria-expanded="true"]',
    ],
    # One chat message, its text inside it, and the sender's name in its group's header.
    "message": [
        "[data-message-id]",
        '[data-is-chat-message], [data-message-text]',
    ],
    "text": [
        '[jsname="dTKtvb"]',
        '[data-message-text]',
        'div[dir="auto"], span[dir="auto"]',
    ],
    "sender": [
        ".poVWob",
        "[data-sender-name]",
        '[data-name]',
    ],
}
#: The first way of each part (what the page is asked for when nothing has been seen yet).
CHAT_SELECTORS = {key: ways[0] for key, ways in CHAT_STRATEGIES.items()}

#: ``pick(key)``: the first strategy of ``key`` that matches anything in the page → [selector, index], else
#: [null, -1]. Shared by the observer and the state check.
_CHAT_PICK_JS = r"""
  const WAYS = __STRATEGIES__;
  const pick = (key) => {
    const ways = WAYS[key] || [];
    for (let i = 0; i < ways.length; i++) { try { if (document.querySelector(ways[i])) return [ways[i], i]; } catch (e) {} }
    return [null, -1];
  };
  const first = (key) => { const [sel] = pick(key); return sel ? document.querySelector(sel) : null; };
"""

#: Reads each message once (by Meet's message id; by sender and text when there is none). Messages found
#: within BACKLOG_MS of the panel first being seen were already in the chat — an earlier call's
#: continuous chat, or what was written before Omni opened the panel: they are marked backlog.
OMNI_CHAT_OBSERVER_JS = r"""
(() => {
  if (window.__omniChatInstalled) return;
  window.__omniChatInstalled = true;
  window.__omniChatQueue = [];
  const SEL = __SELECTORS__;
__PICK__
  const BACKLOG_MS = 3000;
  const seen = new Set();
  let openedAt = 0;
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
  function within(el, key) {          // the first strategy of `key` that matches inside (or on) `el`
    for (const sel of (WAYS[key] || [])) { try { const n = el.matches(sel) ? el : el.querySelector(sel); if (n) return n; } catch (e) {} }
    return null;
  }
  function nameOf(n) {
    return clean(n.getAttribute('data-sender-name') || n.getAttribute('data-name') || n.innerText);
  }
  function sender(el) {
    for (let g = el.parentElement, i = 0; g && i < 6; g = g.parentElement, i++) {
      for (const sel of (WAYS.sender || [])) {
        let n = null;
        try { n = g.matches(sel) ? g : g.querySelector(sel); } catch (e) {}
        if (n && !el.contains(n)) { const who = nameOf(n); if (who) return who; }
      }
    }
    return '';
  }
  function scan() {
    if (!first('input') && !first('open_pressed')) return;
    const now = Date.now();
    if (!openedAt) openedAt = now;
    const [msgSel] = pick('message');
    if (!msgSel) return;
    for (const el of document.querySelectorAll(msgSel)) {
      const text = clean((within(el, 'text') || el).innerText || el.getAttribute('data-message-text'));
      if (!text) continue;
      const id = el.getAttribute('data-message-id') || '';
      const who = sender(el);
      const key = id || (who + '|' + text);
      if (seen.has(key)) continue;
      seen.add(key);
      window.__omniChatQueue.push({ id, sender: who, text, backlog: now - openedAt < BACKLOG_MS });
    }
  }
  setInterval(scan, 1000);
  window.__omniChatDrain = () => { scan(); const out = window.__omniChatQueue.slice(); window.__omniChatQueue = []; return out; };
})();
"""
CHAT_STATE_JS = r"""(() => {
  const SEL = __SELECTORS__;
__PICK__
  const [inputSel, inputVia] = pick('input');
  const input = inputSel ? document.querySelector(inputSel) : null;
  const pressed = first('open_pressed');
  const editable = !!input && !input.disabled && !input.readOnly && input.getAttribute('aria-disabled') !== 'true'
    && input.getAttribute('contenteditable') !== 'false';
  return { open: !!(input || pressed),
           can_send: editable,
           has_input: !!input,
           max_chars: input ? (parseInt(input.getAttribute('maxlength'), 10) || null) : null,
           installed: !!window.__omniChatInstalled,
           via: { input: inputVia, send: pick('send')[1], message: pick('message')[1], open_pressed: pick('open_pressed')[1] } };
})()"""
CHAT_DRAIN_JS = "window.__omniChatDrain ? window.__omniChatDrain() : []"


def _chat_js(template: str) -> str:
    import json
    pick = _CHAT_PICK_JS.replace("__STRATEGIES__", json.dumps(CHAT_STRATEGIES))
    return template.replace("__PICK__", pick).replace("__SELECTORS__", json.dumps(CHAT_SELECTORS))


def chat_readiness(open_: bool, has_input: bool, can_send: bool, gave_up: bool):
    """The join self-check, in words for the owner: ``(ready, reason)``. Ready = the panel is open, the
    chat box was found and it takes text. ``ready`` is None while the bot is still trying to open it."""
    if open_ and has_input and can_send:
        return True, None
    if not open_:
        if gave_up:
            return False, "could not open the chat (Meet's chat button was not found, or did nothing)"
        return None, "opening the chat"
    if not has_input:
        return False, "the chat is open but shows no box to type in (the host may have turned chat off, or Meet changed its page)"
    return False, "the chat box does not take text (the host turned chat off for guests)"


def status_reporter(state):
    """Mirror the chat's problem into the bot's status.json ``error`` — only into an empty field or over
    our own earlier text, so it never hides another error. None when the bot's state has changed shape."""
    if not callable(getattr(state, "set", None)):
        return None
    ours = {"text": None}

    def report(problem):
        current = getattr(state, "error", None)
        if problem and current in (None, ours["text"]):
            ours["text"] = "meeting chat: %s" % problem
            state.set(error=ours["text"])
        elif not problem and ours["text"] and current == ours["text"]:
            ours["text"] = None
            state.set(error=None)
    return report


class ChatKeeper:
    def __init__(self, out_dir, clock=None, report=None):
        import time
        self.out_dir = out_dir
        self.clock = clock or time.time
        self.report = report
        self.last_check = 0.0
        self.open, self.can_send, self.has_input = False, False, False
        self.ready, self.reason, self.via = None, "opening the chat", {}
        self.input_selector, self.send_selector = CHAT_SELECTORS["input"], CHAT_SELECTORS["send"]
        self.max_chars = None                # the chat box's own limit, when Meet states one
        self.attempts, self.failed_ticks = 0, 0
        self.problem = None
        self.seen = self._known_ids()
        self.messages = len(self.seen)
        # Lines already in the outbox belong to an earlier bot process: they are never typed.
        self.outbox_at = self._size(CHAT_OUTBOX_FILE)

    # ── files ──
    def _path(self, name: str) -> str:
        return os.path.join(self.out_dir, name)

    def _size(self, name: str) -> int:
        try:
            return os.path.getsize(self._path(name)) if self.out_dir else 0
        except OSError:
            return 0

    def _known_ids(self) -> set:
        """Messages a previous bot process of this meeting already wrote down (a rejoin shows Meet's chat
        history again): never recorded twice."""
        import json
        ids = set()
        if not self.out_dir:
            return ids
        try:
            with open(self._path(CHAT_MESSAGES_FILE), encoding="utf-8", errors="replace") as f:
                for line in f:
                    try:
                        ids.add(str(json.loads(line)["id"]))
                    except (ValueError, KeyError, TypeError):
                        continue
        except OSError:
            pass
        return ids

    def _append(self, name: str, row: dict) -> None:
        import json
        with open(self._path(name), "a", encoding="utf-8") as f:
            f.write(json.dumps(row) + "\n")

    def _write_status(self, now: float) -> None:
        import json
        tmp = self._path(".omni-chat.tmp")
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"at": now, "open": self.open, "can_send": self.can_send, "max_chars": self.max_chars,
                       "error": self.problem, "messages": self.messages,
                       "ready": self.ready, "reason": self.reason, "via": self.via}, f)
        os.replace(tmp, self._path(CHAT_STATUS_FILE))
        if self.report is not None:
            self.report(self.problem)

    # ── one pass ──
    def tick(self, page) -> None:
        if not self.out_dir or not in_call(page):
            return
        now = self.clock()
        try:
            self._tick(page, now)
            self.failed_ticks = 0
        except Exception as exc:  # noqa: BLE001 — a broken reader is reported, never silent
            self.failed_ticks += 1
            if self.failed_ticks == CHAT_FAILED_TICKS:
                self.problem = "the chat reader keeps failing (%s)" % type(exc).__name__
                sys.stderr.write("omni-meet: chat: %s\n" % self.problem)
                self._write_status(now)

    def _tick(self, page, now: float) -> None:
        if now - self.last_check >= CHAT_PANEL_CHECK_EVERY_S:
            self.last_check = now
            self.keep_open(page)
            self._write_status(now)
        if self.open:
            queued = page.evaluate(CHAT_DRAIN_JS)
            for entry in (e for e in (queued if isinstance(queued, list) else ()) if isinstance(e, dict)):
                self.record(entry, now)
        self.send_pending(page, now)

    def keep_open(self, page) -> None:
        seen = page.evaluate(_chat_js(CHAT_STATE_JS))
        seen = seen if isinstance(seen, dict) else {}
        self.open, self.can_send = bool(seen.get("open")), bool(seen.get("can_send"))
        # An older page answer has no has_input: a box that takes text was certainly found.
        self.has_input = bool(seen.get("has_input", self.can_send))
        limit = seen.get("max_chars")
        self.max_chars = limit if isinstance(limit, int) and not isinstance(limit, bool) and limit > 0 else None
        via = seen.get("via") if isinstance(seen.get("via"), dict) else {}
        self.via = {k: v for k, v in via.items() if isinstance(v, int) and not isinstance(v, bool)}
        self.input_selector = self._way("input")
        self.send_selector = self._way("send")
        before = (self.ready, self.reason)
        self.ready, self.reason = chat_readiness(self.open, self.has_input, self.can_send,
                                                 self.attempts >= CHAT_OPEN_ATTEMPTS)
        if (self.ready, self.reason) != before and self.ready is not None:
            sys.stderr.write("omni-meet: chat %s\n" % (
                "ready (chat box found by way %s, messages by way %s)" % (self.via.get("input", "?"), self.via.get("message", "?"))
                if self.ready else "NOT ready: %s" % self.reason))
        if self.open:
            if self.attempts or self.problem:
                sys.stderr.write("omni-meet: chat panel open\n")
            self.attempts, self.problem = 0, None
            if not seen.get("installed"):
                page.evaluate(_chat_js(OMNI_CHAT_OBSERVER_JS))
            return
        if self.attempts >= CHAT_OPEN_ATTEMPTS:
            if self.problem is None:
                self.problem = "Omni could not open the meeting chat (Meet's chat button was not found, or did nothing)"
                sys.stderr.write("omni-meet: chat: %s\n" % self.problem)
            self.ready, self.reason = chat_readiness(False, False, False, True)
            return
        self.attempts += 1
        btn = _label_button(page, CHAT_BUTTON_LABELS)
        if btn is not None:
            try:
                btn.click(timeout=3_000)
            except Exception:  # noqa: BLE001 — counted as an attempt; the next check sees whether it opened
                pass
        blur(page)

    def _way(self, key: str) -> str:
        """The selector that matched for ``key`` on the last check (the first way when nothing has)."""
        ways = CHAT_STRATEGIES[key]
        i = self.via.get(key, 0)
        return ways[i] if isinstance(i, int) and 0 <= i < len(ways) else ways[0]

    def record(self, entry: dict, now: float) -> None:
        text = " ".join(str(entry.get("text") or "").split())
        sender = " ".join(str(entry.get("sender") or "").split())
        key = str(entry.get("id") or "") or "%s|%s" % (sender, text)
        if not text or key in self.seen:
            return
        self.seen.add(key)
        self.messages += 1
        row = {"ts": now, "sender": sender, "text": text[:4000], "id": key}
        if entry.get("backlog"):
            row["backlog"] = True
        self._append(CHAT_MESSAGES_FILE, row)

    # ── typing ──
    def _new_requests(self) -> list:
        import json
        try:
            with open(self._path(CHAT_OUTBOX_FILE), "rb") as f:
                f.seek(self.outbox_at)
                data = f.read()
        except OSError:
            return []
        end = data.rfind(b"\n") + 1          # only whole lines; a line still being written waits
        self.outbox_at += end
        out = []
        for line in data[:end].splitlines():
            try:
                row = json.loads(line.decode("utf-8", "replace"))
            except ValueError:
                continue
            if isinstance(row, dict) and row.get("id"):
                out.append(row)
        return out

    def send_pending(self, page, now: float) -> None:
        for req in self._new_requests():
            try:
                age = now - float(req.get("at") or 0)
            except (TypeError, ValueError):
                age = CHAT_OUTBOX_MAX_AGE_S + 1
            err = "it waited too long to be typed" if age > CHAT_OUTBOX_MAX_AGE_S else self.send(page, str(req.get("text") or ""))
            if err:
                sys.stderr.write("omni-meet: chat: message not sent (%s)\n" % err)
            self._append(CHAT_RECEIPTS_FILE, {"id": req["id"], "ok": err is None, "error": err, "at": self.clock()})

    def send(self, page, text: str):
        """Type one message into the chat box and press Enter. None = Meet took it; otherwise why not."""
        text = " ".join(text.split())
        if not text:
            return "nothing to send"
        if len(text) > CHAT_MAX_CHARS:
            return "longer than %d characters" % CHAT_MAX_CHARS
        box = None
        try:
            box = page.locator(self.input_selector).first
            if not box.count():
                # The way that matched at the last check is gone (Meet re-rendered): try every way once.
                for way in CHAT_STRATEGIES["input"]:
                    box = page.locator(way).first
                    if box.count():
                        self.input_selector = way
                        break
                else:
                    return "Meet shows no chat box (the chat panel is closed, or the host turned chat off)"
            box.fill(text, timeout=5_000)
            if _left_in(box) != text:        # Meet cut it (its own length limit): never send half a reply
                _clear(box)
                return "Meet's chat box did not take the whole message (%d characters)" % len(text)
            box.press("Enter", timeout=5_000)
            if not _left_in(box):
                return None
            button = page.locator(self.send_selector).first
            if not button.count():
                for way in CHAT_STRATEGIES["send"]:
                    button = page.locator(way).first
                    if button.count():
                        break
            if button.count():
                button.click(timeout=3_000)
                if not _left_in(box):
                    return None
            _clear(box)
            return "Meet did not take the message"
        except Exception as exc:  # noqa: BLE001
            _clear(box)
            return "typing into the chat failed (%s)" % type(exc).__name__
        finally:
            blur(page)


def _clear(box) -> None:
    """Never leave an unsent reply in the chat box for a later Enter."""
    try:
        if box is not None:
            box.fill("", timeout=3_000)
    except Exception:  # noqa: BLE001
        pass


def _left_in(box) -> str:
    """What is still in the chat box (empty once Meet has sent it)."""
    try:
        return (box.input_value(timeout=3_000) or "").strip()
    except Exception:  # noqa: BLE001 — a contenteditable box has no value
        return (box.inner_text(timeout=3_000) or "").strip()


class _KeptPage:
    """The page the bot's drain loop sees: identical, except each caption drain first lets the keepers
    (captions, then chat) run on the same thread (Playwright's sync API is single-threaded)."""

    def __init__(self, page, *keepers):
        self._page = page
        self._keepers = keepers

    def evaluate(self, js, *args, **kwargs):
        if isinstance(js, str) and "__hermesMeetDrain" in js:
            for keeper in self._keepers:
                try:
                    keeper.tick(self._page)
                except Exception:  # noqa: BLE001
                    pass
        return self._page.evaluate(js, *args, **kwargs)

    def __getattr__(self, name):
        return getattr(self._page, name)


def keep_captions_on(bot) -> bool:
    original = getattr(bot, "_drain_loop", None)
    if not callable(original):
        return False
    # The bot installs its caption observer by evaluating this attribute right after joining.
    bot._CAPTION_OBSERVER_JS = OMNI_CAPTION_OBSERVER_JS

    def _drain_loop(page, *args, **kwargs):
        # The stock loop is (page, cfg, state, rt, stop_flag): state.set(error=…) is the bot's status.json.
        state = args[1] if len(args) > 1 else None
        chat = ChatKeeper(os.environ.get("HERMES_MEET_OUT_DIR"), report=status_reporter(state))
        return original(_KeptPage(page, CaptionKeeper(bot), chat), *args, **kwargs)
    bot._drain_loop = _drain_loop
    return True


def main() -> None:
    import importlib
    package = bot_package(sys.argv)
    patched = False
    try:
        openai_client = importlib.import_module(package + ".realtime.openai_client")
        patched = disable_conversational_voice(openai_client)
    except Exception as exc:  # noqa: BLE001 — never let a patch failure stop listening
        sys.stderr.write("omni-meet: voice patch unavailable (%s)\n" % exc)
    if not patched:
        os.environ["HERMES_MEET_MODE"] = "transcribe"
        sys.stderr.write("omni-meet: listening only (could not disable the bot's own voice)\n")
    else:
        sys.stderr.write("omni-meet: bot voice is Omni's speech path only\n")
    try:
        bot = importlib.import_module(package + ".meet_bot")
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write("omni-meet: cannot import the bot (%s); running it unmodified\n" % exc)
        bot = None
    if bot is not None and callable(getattr(bot, "run_bot", None)):
        sys.stderr.write("omni-meet: browser is %s\n" % ("installed Google Chrome" if use_installed_chrome(bot)
                                                          else "the bot's own Chromium"))
        out_dir = os.environ.get("HERMES_MEET_OUT_DIR") or "/tmp"
        profile = profile_for(os.environ.get("HERMES_MEET_AUTH_STATE", ""))
        sys.stderr.write("omni-meet: signed in via %s\n" % ("Omni's Chrome profile" if profile else "nothing (guest)"))
        sys.stderr.write("omni-meet: camera off before join %s; launch patch %s; caption and chat keepers %s\n" % (
            "armed" if keep_camera_off(bot) else "UNAVAILABLE",
            "on" if patch_launch(out_dir, profile, chrome_user_agent()) else "UNAVAILABLE",
            "armed" if keep_captions_on(bot) else "UNAVAILABLE"))
        sys.exit(bot.run_bot())
    runpy.run_module(package + ".meet_bot", run_name="__main__", alter_sys=True)


if __name__ == "__main__":
    main()
