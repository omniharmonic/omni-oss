"""The meeting chat, from the gateway's side: read what the bot saw, and hand it a reply to type.

The bot (bot_launcher.ChatKeeper, in the bot's own process — the only thing that touches Meet's page)
keeps four files beside ``transcript.txt`` in the meeting's folder:

* ``chat.jsonl``          one ``{ts, sender, text, id}`` object per chat message it read (``backlog: true``
                          on messages that were already there when it opened the chat);
* ``chat-outbox.jsonl``   written HERE: ``{id, text, at}`` — a reply to type into the chat;
* ``chat-receipts.jsonl`` the bot's answer to each outbox line: ``{id, ok, error, at}``;
* ``omni-chat.json``      the bot's own view of the chat panel:
                          ``{at, open, can_send, max_chars, error, messages, ready, reason, via}``.
                          ``ready`` is its self-check after joining (the panel opened, the chat box was
                          found and takes text); ``reason`` says why not; ``via`` says which of the ways
                          it knows to find each part of Meet's chat matched.

The folder is under Hermes' home, a guard path: no Omni turn can write the outbox (store.py has the
same argument for the grants). Only the conductor calls ``post``, and only after its own checks.

The file names and the length limit are kept in step with bot_launcher (a test checks): the launcher runs
as a bare script and cannot import this module.
"""

from __future__ import annotations

import contextlib
import json
import time
import uuid
from pathlib import Path
from typing import Any, Dict, List, Optional

MESSAGES_FILE = "chat.jsonl"
OUTBOX_FILE = "chat-outbox.jsonl"
RECEIPTS_FILE = "chat-receipts.jsonl"
STATUS_FILE = "omni-chat.json"
#: The most Omni ever writes in one chat message …
MAX_CHARS = 1000
#: … and what it writes when the bot could not read a limit from Meet's chat box. Meet is believed to cap
#: a chat message at 500 characters (not checked against a live call): a longer one would be refused.
DEFAULT_CHARS = 500

#: How long the bot gets to type one message. It looks at the outbox about once a second, refuses a line
#: older than bot_launcher.CHAT_OUTBOX_MAX_AGE_S (15 s) and needs at most about 15 s to type one, so a
#: message the conductor gave up on is never typed afterwards.
SEND_TIMEOUT_S = 40.0
#: The bot rewrites omni-chat.json every few seconds; an older one says nothing about now.
STATUS_FRESH_S = 60.0


class ChatError(RuntimeError):
    pass


def read(meeting_dir: Optional[str]) -> str:
    """chat.jsonl as text (``rules.parse_chat`` reads it); empty when there is none."""
    if not meeting_dir:
        return ""
    try:
        return (Path(meeting_dir) / MESSAGES_FILE).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def reset(meeting_dir: Optional[str]) -> None:
    """A new join of a meeting (not a rejoin): forget the chat of an earlier call with the same Meet code,
    as the bot does with the transcript."""
    if not meeting_dir:
        return
    for name in (MESSAGES_FILE, OUTBOX_FILE, RECEIPTS_FILE, STATUS_FILE):
        with contextlib.suppress(OSError):
            (Path(meeting_dir) / name).unlink()


def _status(meeting_dir: Optional[str], now: Optional[float]) -> Dict[str, Any]:
    """The bot's latest omni-chat.json, or {} when there is none or it is old."""
    if not meeting_dir:
        return {}
    try:
        data = json.loads((Path(meeting_dir) / STATUS_FILE).read_text(encoding="utf-8"))
        at = float(data.get("at") or 0)
    except (OSError, ValueError, TypeError, AttributeError):
        return {}
    if (now if now is not None else time.time()) - at > STATUS_FRESH_S:
        return {}
    return data


def problem(meeting_dir: Optional[str], now: Optional[float] = None) -> Optional[str]:
    """What the bot says is wrong with the chat right now, or None (also when it has said nothing lately)."""
    err = _status(meeting_dir, now).get("error")
    return str(err)[:300] if err else None


def ready(meeting_dir: Optional[str], now: Optional[float] = None):
    """``(ready, reason)`` from the bot's self-check: True = Omni can read and write the chat; False = it
    cannot, and why (words for the owner); None = not known (no fresh word from the bot, or it is still
    opening the panel)."""
    st = _status(meeting_dir, now)
    if not st:
        return None, None
    if st.get("ready") is True:
        return True, None
    if st.get("ready") is False:
        return False, str(st.get("reason") or st.get("error") or "the chat is not usable")[:300]
    if "ready" not in st:                    # a bot from before the self-check
        if st.get("error"):
            return False, str(st["error"])[:300]
        return (True, None) if st.get("open") and st.get("can_send") else (None, None)
    return None, None


def limit(meeting_dir: Optional[str], now: Optional[float] = None) -> int:
    """How long one chat message may be here: the limit Meet's chat box states (when the bot could read
    one), else DEFAULT_CHARS — and never more than MAX_CHARS."""
    stated = _status(meeting_dir, now).get("max_chars")
    if isinstance(stated, int) and not isinstance(stated, bool) and stated > 0:
        return min(stated, MAX_CHARS)
    return DEFAULT_CHARS


def _rows(path: Path) -> List[Dict[str, Any]]:
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []
    out = []
    for line in lines:
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict):
            out.append(row)
    return out


def _norm(text: str) -> str:
    return " ".join((text or "").split()).lower()


def own_texts(meeting_dir: Optional[str]) -> set:
    """Everything Omni has typed into this chat (the outbox), whitespace-normalised and lower-cased.
    The bot does not always read Omni's own messages back under Omni's name: on 2026-12-09 every reply
    came back in chat.jsonl as sent by "Alex Morgan" (the sender is read from the header of the group a
    message sits in). A reply that named Omni would then start a turn answering itself; is_own() lets the
    conductor drop those."""
    if not meeting_dir:
        return set()
    return {_norm(str(r.get("text") or "")) for r in _rows(Path(meeting_dir) / OUTBOX_FILE)} - {""}


def is_own(text: str, own: set) -> bool:
    return bool(own) and _norm(text) in own


def post(meeting_dir: Optional[str], text: str, timeout: float = SEND_TIMEOUT_S, sleep=time.sleep, clock=time.time) -> None:
    """Have the bot type ``text`` into the meeting chat, and wait until it says it did.
    Raises ChatError when it could not, or did not answer in time."""
    text = " ".join((text or "").split())
    if not text:
        raise ChatError("nothing to write")
    if len(text) > MAX_CHARS:
        raise ChatError("longer than %d characters" % MAX_CHARS)
    if not meeting_dir or not Path(meeting_dir).is_dir():
        raise ChatError("this meeting has no folder to reach the bot through")
    ident = uuid.uuid4().hex
    with open(Path(meeting_dir) / OUTBOX_FILE, "a", encoding="utf-8") as f:
        f.write(json.dumps({"id": ident, "text": text, "at": clock()}) + "\n")
    deadline = clock() + timeout
    while True:
        for row in _rows(Path(meeting_dir) / RECEIPTS_FILE):
            if row.get("id") == ident:
                if row.get("ok") is True:
                    return
                raise ChatError(str(row.get("error") or "the bot could not type it")[:300])
        if clock() >= deadline:
            raise ChatError("the meeting bot did not confirm the message within %d seconds" % int(timeout))
        sleep(0.25)
