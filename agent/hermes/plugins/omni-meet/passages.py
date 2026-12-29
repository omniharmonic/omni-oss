"""Cutting a reply into speakable passages while it is still being written — pure functions, no I/O.

The rules are written down once, in docs/omni/meetings.md ("How a spoken answer is cut"), and the Omni
app's voice mode (Prism ``swift/Omni/Sources/OmniCore/Voice``: ``SentenceStream`` and the passage
packer) is meant to feel the same. In short, a cut is a place a person would breathe:

* **Only at a sentence end**, or, in a sentence too long for one breath, at a clause boundary: after
  ``, ; :`` followed by a space, at a dash, or before a conjunction ("and", "but", "because" …).
  Never inside a number ("1,250", "3.5", "3:30"), an abbreviation ("e.g.", "Dr.", "p.m."), an initial,
  a link or address, a quotation or a parenthesis. Never in the middle of a phrase by character count
  (the last resort, a word boundary, only for a sentence longer than the engine accepts at all).
* **The first passage** is the first sentence when it is short (``first_max_chars``), else its first
  natural clause — so speech starts on a whole thought, not on an 80-character slice.
* **Later passages** are whole sentences; the speaker groups the ones that are ready up to the engine's
  ``pack_chars`` when it takes the next one (speech.py), so one synthesis carries several sentences and
  their intonation runs on naturally. A sentence longer than ``pack_chars`` is cut at its clauses.
* ``clause_chars`` is NOT used to cut (as in the app since 2026-12-08): splitting every sentence over an
  engine's clause size and speaking the pieces alone is what made speech choppy. It only tells the
  speaker that an engine renders at about real time (a longer head start, speech.py).

The cutter works on offsets into the text: the raw slices it hands over join back into EXACTLY the text
it was given (``Packer.pieces``), and feeding the text in any number of pieces gives the same cuts as
feeding it whole. Only text followed by whitespace counts as a finished sentence; ``flush`` hands over
whatever is left (the end of the reply, or the text before a tool call).
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import List, Optional, Tuple

#: The first passage of a reply is its first sentence when that is at most this long; a longer one
#: starts on its first clause.
FIRST_MAX_CHARS = 100
#: No clause chunk is shorter than this; a break that would leave one is not taken.
MIN_CLAUSE = 12

_TERMINATORS = ".!?…"
_CLOSERS = "\"')]}*_`”’»›"
_ABBREVIATIONS = frozenset({
    "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "mt", "ft", "vs", "etc", "e.g", "i.e", "eg", "ie", "cf",
    "a.m", "p.m", "u.s", "u.k", "no", "inc", "ltd", "co", "corp", "dept", "approx", "est", "fig", "vol", "rev",
    "gen", "gov", "sen", "rep", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
})
#: Words a long sentence may be broken BEFORE (the break goes at the space in front of them).
_CONJUNCTIONS = ("and", "but", "or", "so", "because", "which", "while", "although", "though", "whereas", "then",
                 "unless", "until", "since")


@dataclass(frozen=True)
class Limits:
    max_chars: int = 300
    pack_chars: int = 300
    clause_chars: Optional[int] = None
    first_max_chars: int = FIRST_MAX_CHARS

    def clean(self) -> "Limits":
        mx = max(20, int(self.max_chars or 300))
        pack = max(1, min(int(self.pack_chars or mx), mx))
        clause = self.clause_chars
        clause = max(MIN_CLAUSE * 2, min(int(clause), mx)) if clause else None
        return Limits(mx, pack, clause, max(1, min(int(self.first_max_chars or FIRST_MAX_CHARS), mx)))


@dataclass(frozen=True)
class Passage:
    text: str
    #: False for a clause chunk: it is spoken on its own and never merged with a neighbour.
    joins: bool = True


# ── sentence ends ───────────────────────────────────────────────────────────

def _protected_dot(text: str, i: int, run_end: int) -> bool:
    """Dots that do not end a sentence: list numbering at a line start ("1."), initials ("J."), and
    common abbreviations ("Dr.", "e.g.", "p.m.")."""
    if text[i] != "." or run_end != i + 1:
        return False
    start = i
    while start > 0 and not text[start - 1].isspace():
        start -= 1
    token = text[start:i].lstrip("\"'([{*_`“‘")
    if token and token.isdigit():
        k = start
        while k > 0 and text[k - 1] in " \t":
            k -= 1
        if k == 0 or text[k - 1] == "\n":
            return True
    if len(token) == 1 and token.isalpha() and token.isupper():
        return True                      # an initial: "J. Smith"
    return token.lower() in _ABBREVIATIONS


_LIST_ITEM = re.compile(r"(?:\d{1,2}[.)]|[-*•])[ \t]+\S")


def boundaries(text: str, start: int = 0) -> List[int]:
    """Offsets (after ``start``) of each completed sentence's end: directly after its closing punctuation
    (and before the whitespace that proves it is finished), or after a blank line."""
    out: List[int] = []
    i, n = start, len(text)
    while i < n:
        c = text[i]
        if c == "\n":
            j = i + 1
            while j < n and text[j] in " \t\r":
                j += 1
            if j < n and text[j] == "\n":
                out.append(j + 1)
                i = j + 1
                continue
            if _LIST_ITEM.match(text, j) and i > start and text[start:i].strip():
                out.append(i + 1)        # a list item starts on this line: the line before it is finished
                i += 1
                continue
        if c in _TERMINATORS:
            j = i
            while j < n and text[j] in _TERMINATORS:
                j += 1
            run_end = j
            while j < n and text[j] in _CLOSERS:
                j += 1
            if j < n and text[j].isspace() and not _protected_dot(text, i, run_end):
                out.append(j)
            i = max(j, i + 1)
            continue
        i += 1
    return out


class SentenceStream:
    """A growing text → its finished sentences, each once."""

    def __init__(self) -> None:
        self._text = ""
        self._done = 0

    def feed(self, delta: str) -> List[str]:
        self._text += delta or ""
        out = []
        for end in boundaries(self._text, self._done):
            if end > self._done:
                s = self._text[self._done:end].strip()
                self._done = end
                if s:
                    out.append(s)
        return out

    def flush(self) -> List[str]:
        """Everything not yet emitted, an unterminated last sentence included."""
        out = self.feed("")
        rest = self._text[self._done:].strip()
        self._done = len(self._text)
        if rest:
            out.append(rest)
        return out


# ── clause boundaries ───────────────────────────────────────────────────────

_PUNCT_CUT = re.compile(r"[,;:](?=\s)|—|–(?=\s)|(?<=\s)-(?=\s)")
_CONJ_CUT = re.compile(r"\s(?=(?:%s)\b)" % "|".join(_CONJUNCTIONS), re.IGNORECASE)


def _masks(seg: str) -> List[bool]:
    """True where a break may NOT go: inside a link/address token, a quotation or a parenthesis."""
    blocked = [False] * len(seg)
    for m in re.finditer(r"\S+", seg):
        tok = m.group(0).lower()
        if "://" in tok or tok.startswith("www.") or "@" in tok:
            for k in range(m.start(), m.end()):
                blocked[k] = True
    in_quote, depth = False, 0
    for k, ch in enumerate(seg):
        if ch == '"':
            in_quote = not in_quote
        elif ch == "“":
            in_quote = True
        elif ch == "”":
            in_quote = False
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth = max(0, depth - 1)
        if in_quote or depth:
            blocked[k] = True
    return blocked


def _cuts_in(seg: str) -> Tuple[List[int], List[int]]:
    """Clause breaks in ``seg`` (offsets where the next chunk starts), punctuation breaks and conjunction
    breaks separately. Never inside a number ("5, 2026"), after "e.g."/"i.e.", inside a link, address,
    quotation or parenthesis."""
    blocked = _masks(seg)
    punct: List[int] = []
    for m in _PUNCT_CUT.finditer(seg):
        i = m.start()
        if blocked[i]:
            continue
        ch = seg[i]
        if ch == ",":
            after = seg[i + 1:].lstrip()
            if i > 0 and seg[i - 1].isdigit() and after[:1].isdigit():
                continue
            before = seg[:i].split()
            if before and before[-1].lower() in ("e.g.", "i.e.", "eg.", "ie.", "etc."):
                continue
        if ch in "—–" and i > 0 and seg[i - 1].isdigit() and seg[i + 1:i + 2].isdigit():
            continue
        punct.append(i + 1)
    conj: List[int] = []
    for m in _CONJ_CUT.finditer(seg):
        i = m.start()
        if blocked[i] or (i > 0 and seg[i - 1] in ",;:—–-"):
            continue                     # right after punctuation: that break is already there
        conj.append(i)
    return punct, conj


def _clause_cuts(sentence: str) -> List[int]:
    p, c = _cuts_in(sentence)
    return sorted(set(p + c))


def clauses(sentence: str, max_chars: int) -> List[str]:
    """One sentence as clause chunks of at most ``max_chars`` where it can be broken. No usable break:
    the sentence is returned whole. The chunks joined with spaces give back the sentence."""
    if len(sentence) <= max_chars:
        return [sentence]
    cuts = _clause_cuts(sentence)
    out, start = [], 0
    while len(sentence) - start > max_chars:
        usable = [c for c in cuts if c - start >= MIN_CLAUSE and len(sentence[c:].strip()) >= MIN_CLAUSE]
        within = [c for c in usable if c - start <= max_chars]
        cut = within[-1] if within else (usable[0] if usable else None)
        if cut is None:
            break
        out.append(sentence[start:cut].strip())
        start = cut
        cuts = [c for c in cuts if c > cut]
    tail = sentence[start:].strip()
    if tail:
        out.append(tail)
    return out or [sentence]


def split_words(text: str, max_chars: int) -> List[str]:
    """``text`` in pieces of at most ``max_chars``, cut between words (a single longer word is cut hard).
    The last resort, for a passage longer than an engine accepts at all."""
    out, current = [], ""
    for word in text.split():
        while len(word) > max_chars:
            if current:
                out.append(current)
                current = ""
            out.append(word[:max_chars])
            word = word[max_chars:]
        if not word:
            continue
        if not current:
            current = word
        elif len(current) + 1 + len(word) <= max_chars:
            current += " " + word
        else:
            out.append(current)
            current = word
    if current:
        out.append(current)
    return out


# ── the cutter ──────────────────────────────────────────────────────────────

class Packer:
    """Reply text, as it streams, → passages ready to be spoken. Each call returns what became ready.
    ``pieces`` keeps the raw slices handed over; joined, they are exactly the text fed so far (up to
    what is still being held for its sentence to finish)."""

    def __init__(self, limits: Optional[Limits] = None) -> None:
        self.limits = (limits or Limits()).clean()
        self._text = ""
        self._done = 0
        self._first = True
        self._mid = False                                  # the last cut was inside a sentence
        self.pieces: List[str] = []

    def feed(self, delta: str) -> List[Passage]:
        self._text += delta or ""
        return self._emit(final=False)

    def flush(self) -> List[Passage]:
        return self._emit(final=True)

    def _emit(self, final: bool) -> List[Passage]:
        out: List[Passage] = []
        while True:
            nxt = self._next(final)
            if nxt is None:
                return out
            cut, joins = nxt
            raw = self._text[self._done:cut]
            self._done = cut
            self.pieces.append(raw)
            text = " ".join(raw.split())
            if text:
                self._first = False
                out.append(Passage(text, joins))

    # A cut is an offset into self._text; the passage is text[done:cut].
    def _next(self, final: bool) -> Optional[Tuple[int, bool]]:
        text, start = self._text, self._done
        if start >= len(text):
            return None
        if not text[start:].strip():
            return (len(text), True) if final else None
        lim = self.limits
        ends = boundaries(text, start)
        end = ends[0] if ends else (len(text) if final else None)
        hi = end if end is not None else len(text)
        lead = len(text[start:hi]) - len(text[start:hi].lstrip())
        s0 = start + lead                                  # where the words begin
        length = len(text[s0:hi].rstrip())                 # the sentence so far, as spoken
        seg = text[s0:hi]
        punct, conj = _cuts_in(seg)

        def usable(cuts: List[int], lo: int, top: int) -> List[int]:
            # A break leaves at least MIN_CLAUSE on both sides; with the sentence still being written,
            # "after" is measured to what has arrived (more can only come later).
            rest_after = lambda c: len(seg[c:].strip())  # noqa: E731
            return [c for c in cuts if lo <= c <= top and rest_after(c) >= MIN_CLAUSE]

        def best(lo: int, top: int, latest: bool = True) -> Optional[int]:
            for cuts in (punct, conj):                    # punctuation first, a conjunction only if none
                ok = usable(cuts, lo, top)
                if ok:
                    return s0 + (ok[-1] if latest else ok[0])
            return None

        if self._first:
            first = lim.first_max_chars
            if end is not None and length <= first:
                return end, True
            if end is None and length < first + MIN_CLAUSE:
                return None                                # it may still end in time (or a break may still fit): wait
            c = best(MIN_CLAUSE, first)                    # the last natural break that fits
            if c is None:
                c = best(first + 1, min(lim.pack_chars, lim.max_chars), latest=False)
            if c is not None:
                return c, True
            if end is not None and length <= lim.max_chars:
                return end, True
            if length > lim.max_chars:
                return self._word_cut(s0, lim.max_chars), False
            return None

        # Later passages are whole sentences (the speaker packs them up to pack_chars). clause_chars is NOT
        # used to cut (2026-12-08: cutting every sentence over Orpheus' 60 characters made the app's
        # build 43 sound choppy). Only a sentence longer than pack_chars is cut, at its clauses.
        limit = lim.pack_chars
        if end is not None and length <= limit:
            self._mid = False
            return end, True
        if end is None and length < limit + MIN_CLAUSE:
            return None
        c = best(MIN_CLAUSE, limit)
        if c is not None:
            self._mid = True
            return c, False
        if end is not None and length <= lim.max_chars:
            self._mid = False
            return end, True
        if length > lim.max_chars:
            self._mid = True
            return self._word_cut(s0, lim.max_chars), False
        return None

    def _word_cut(self, s0: int, max_chars: int) -> int:
        """The last space within ``max_chars`` of ``s0`` (or a hard cut inside one over-long word)."""
        window = self._text[s0:s0 + max_chars + 1]
        k = window.rstrip().rfind(" ") if len(window) > max_chars else -1
        return s0 + k if k > 0 else s0 + max_chars


def chunk_text(text: str, limits: Optional[Limits] = None) -> List[str]:
    """The raw slices a whole ``text`` is cut into; ``"".join(...) == text``."""
    p = Packer(limits)
    p.feed(text)
    p.flush()
    return list(p.pieces)


def pack(queue: List[Passage], pack_chars: int) -> Passage:
    """Take the next passage off ``queue`` (in place), joined with the joinable passages that follow it
    while the whole stays within ``pack_chars``. A clause chunk is always taken alone."""
    first = queue.pop(0)
    if not first.joins:
        return first
    text = first.text
    while queue and queue[0].joins and len(text) + 1 + len(queue[0].text) <= pack_chars:
        text += " " + queue.pop(0).text
    return Passage(text, True)


def ready_chars(queue: List[Passage]) -> int:
    """How much the next ``pack`` would take: the head and the joinable passages right behind it."""
    if not queue:
        return 0
    if not queue[0].joins:
        return len(queue[0].text)
    n = len(queue[0].text)
    for p in queue[1:]:
        if not p.joins:
            break
        n += 1 + len(p.text)
    return n
