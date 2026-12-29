"""Speaking exact words in the Omni voice: text → passages → streamed audio → the bot's microphone.

The stock google_meet plugin "speaks" by sending the text to OpenAI's Realtime model as a USER turn,
so what is heard is that model's reply to the text, not the text. Approving words would not bind
what is said. Here the words are synthesized verbatim:

* **Which voice** is not decided here: ``voice.plan()`` reads the owner's "Omni voice is powered by…"
  setting from Prism before each answer, and Prism's own engines make the audio (voice.py). Hermes'
  ``tts.*`` configuration is no longer what a meeting speaks with.
* **Streaming.** An answer is spoken passage by passage while the rest is still being written
  (passages.py). ``Speaker`` takes checked passages, has each synthesized (streamed PCM where the
  engine streams) and hands the audio to ``Player`` as it arrives, so speech starts on the first
  sentence instead of after the whole answer and a whole MP3.
* **One ffmpeg per answer**, playing into the BlackHole virtual microphone (audiotoolbox output, the
  device found by NAME in ffmpeg's output-device list) and fed at real time: real audio when there is
  some, silence when there is not, so the device never runs dry between passages. The bot's own
  long-running relay (it tails ``speaker.pcm`` into one ffmpeg that lives for the whole meeting) played
  the first line and then nothing in the live test on 2026-11-13, while a fresh ffmpeg was heard at
  once; hence a fresh one per answer, never left idle. ``speaker.pcm`` still marks a meeting joined
  with its voice on; nothing is written to it.
* **Nothing unchecked is voiced.** ``Speaker`` asks its ``gate`` immediately before each passage is
  synthesized (is speaking still approved, is the room still what the passage was checked for, did
  the owner say stop), and synthesis stays at most ``LOOKAHEAD_S`` ahead of what is being heard. A gate
  that says no stops the audio at once; what was not voiced is reported, never played.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

from . import passages, voice

SAMPLE_RATE = 24000


class SpeechError(RuntimeError):
    pass


def ffmpeg() -> str:
    for c in (shutil.which("ffmpeg"), "/opt/homebrew/bin/ffmpeg"):
        if c and os.access(c, os.X_OK):
            return c
    raise SpeechError("ffmpeg not found")


def synthesize(text: str) -> List[str]:
    """Audio files for ``text`` from Hermes' configured TTS provider."""
    try:
        from tools.tts_tool import text_to_speech_tool
    except ImportError as exc:
        raise SpeechError("Hermes text-to-speech is unavailable: %s" % exc) from exc
    out = Path(tempfile.mkdtemp(prefix="omni-meet-tts-")) / "line.mp3"
    result = json.loads(text_to_speech_tool(text, output_path=str(out)))
    if not result.get("success"):
        raise SpeechError("text-to-speech failed: %s" % str(result.get("error") or result)[:200])
    paths = result.get("file_paths") or [result.get("file_path")]
    paths = [p for p in paths if p and os.path.isfile(p)]
    if not paths:
        raise SpeechError("text-to-speech produced no audio")
    return paths


def files_to_pcm(paths: List[str]) -> bytes:
    pcm = b""
    for p in paths:
        r = subprocess.run([ffmpeg(), "-hide_banner", "-loglevel", "error", "-i", p,
                            "-f", "s16le", "-ar", str(SAMPLE_RATE), "-ac", "1", "-"],
                           capture_output=True, timeout=120, stdin=subprocess.DEVNULL)
        if r.returncode != 0 or not r.stdout:
            raise SpeechError("audio conversion failed: %s" % r.stderr.decode(errors="replace")[-200:])
        pcm += r.stdout
    return pcm


def to_pcm(paths: List[str]) -> bytes:
    """One clip for ``play``: a quarter second of silence before and after, so the first word is not
    clipped by the mic gate."""
    pad = b"\x00\x00" * (SAMPLE_RATE // 4)
    return pad + files_to_pcm(paths) + pad


VOICE_DEVICE = "BlackHole 2ch"
_PLAY_LOCK = threading.Lock()


def output_device_index(name: str = VOICE_DEVICE, run=subprocess.run) -> str:
    """ffmpeg's audiotoolbox OUTPUT index for the device called ``name`` (the stock bot looks the name up
    in the avfoundation INPUT list, a different numbering)."""
    r = run([ffmpeg(), "-hide_banner", "-f", "lavfi", "-i", "anullsrc=r=%d:cl=mono" % SAMPLE_RATE, "-t", "0.02",
             "-f", "audiotoolbox", "-list_devices", "true", "-"],
            capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL)
    for line in (r.stderr or "").splitlines():
        m = re.search(r"\[(\d+)\]\s+(.+?),\s*\S+\s*$", line)
        if m and m.group(2).strip().lower() == name.lower():
            return m.group(1)
    raise SpeechError("%s is not an audio output on this Mac (brew install --cask blackhole-2ch)" % name)


def play(meeting_dir: Path, pcm: bytes, run=subprocess.run) -> float:
    """Play the clip into Omni's virtual microphone now (one at a time). Returns its length in seconds."""
    if not (Path(meeting_dir) / "speaker.pcm").exists():
        raise SpeechError("the bot has no voice in this meeting (not joined with speaking on)")
    seconds = len(pcm) / 2 / SAMPLE_RATE
    with _PLAY_LOCK:
        index = output_device_index(run=run)
        r = run([ffmpeg(), "-hide_banner", "-loglevel", "error", "-f", "s16le", "-ar", str(SAMPLE_RATE), "-ac", "1",
                 "-i", "-", "-f", "audiotoolbox", "-audio_device_index", index, "-"],
                input=pcm, capture_output=True, timeout=seconds + 30)
        if r.returncode != 0:
            err = r.stderr.decode(errors="replace") if isinstance(r.stderr, bytes) else str(r.stderr)
            raise SpeechError("playing into %s failed: %s" % (VOICE_DEVICE, err[-200:]))
    return seconds


# ── streamed speech ─────────────────────────────────────────────────────────

BYTES_PER_SECOND = SAMPLE_RATE * 2
_FRAME = BYTES_PER_SECOND // 50          # 20 ms
_DEVICE_INDEX: Dict[str, str] = {}


def _cached_device_index(name: str = VOICE_DEVICE) -> str:
    if name not in _DEVICE_INDEX:
        _DEVICE_INDEX[name] = output_device_index(name)
    return _DEVICE_INDEX[name]


class Player:
    """One answer's audio into Omni's virtual microphone, fed at real time.

    ``write`` never blocks: audio is queued and a feeder thread hands ffmpeg just enough to stay
    ``LEAD_S`` ahead of the clock — queued audio when there is some, silence when there is not. So the
    output device is never starved between passages, and ``stop`` is immediate (what was queued but not
    yet due is simply never written)."""

    LEAD_S = 0.25
    TAIL_S = 0.25

    def __init__(self, meeting_dir: Path, popen=subprocess.Popen, device_index: Callable[[], str] = _cached_device_index,
                 clock=time.monotonic, sleep=time.sleep):
        self.meeting_dir = Path(meeting_dir)
        self._popen, self._device_index, self._clock, self._sleep = popen, device_index, clock, sleep
        self._lock = threading.Lock()
        self._buffer = bytearray()
        self._proc = None
        self._thread: Optional[threading.Thread] = None
        self._closing = self._stopped = False
        self._real_bytes = 0
        self.started_at: Optional[float] = None       # clock() when ffmpeg was started
        self.first_audio_at: Optional[float] = None   # clock() when the first real audio was handed over
        self.last_audio_at: Optional[float] = None
        self.error: Optional[str] = None

    def start(self) -> None:
        if not (self.meeting_dir / "speaker.pcm").exists():
            raise SpeechError("the bot has no voice in this meeting (not joined with speaking on)")
        index = self._device_index()
        try:
            self._proc = self._popen(
                [ffmpeg(), "-hide_banner", "-loglevel", "error", "-probesize", "32", "-analyzeduration", "0",
                 "-f", "s16le", "-ar", str(SAMPLE_RATE), "-ac", "1", "-i", "-",
                 "-f", "audiotoolbox", "-audio_device_index", index, "-"],
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError as exc:
            raise SpeechError("could not start audio playback (%s)" % type(exc).__name__) from exc
        try:
            os.set_blocking(self._proc.stdin.fileno(), False)      # a device that stops taking audio must not hang us
        except Exception:  # noqa: BLE001 — a test double without a real pipe
            pass
        self.started_at = self._clock()
        self._thread = threading.Thread(target=self._feed, name="omni-meet-player", daemon=True)
        self._thread.start()

    def write(self, pcm: bytes) -> None:
        if self.error:
            raise SpeechError(self.error)
        with self._lock:
            self._buffer += pcm

    def backlog_seconds(self) -> float:
        with self._lock:
            return len(self._buffer) / BYTES_PER_SECOND

    def spoken_seconds(self) -> float:
        return self._real_bytes / BYTES_PER_SECOND

    def _feed(self) -> None:
        start, sent, tail = self._clock(), 0, None
        try:
            while not self._stopped:
                due = int((self._clock() - start + self.LEAD_S) * BYTES_PER_SECOND) - sent
                if due < _FRAME:
                    self._sleep(0.005)
                    continue
                with self._lock:
                    take = min(len(self._buffer), due) // 2 * 2
                    chunk = bytes(self._buffer[:take])
                    del self._buffer[:take]
                    empty = not self._buffer
                if chunk:
                    now = self._clock()
                    if self.first_audio_at is None:
                        self.first_audio_at = now
                    self.last_audio_at = now
                    self._real_bytes += len(chunk)
                elif self._closing and empty:
                    # Everything has been handed over: a short tail of silence, then done.
                    tail = self._clock() if tail is None else tail
                    if self._clock() - tail >= self.TAIL_S + self.LEAD_S:
                        break
                    chunk = b"\x00" * _FRAME
                else:
                    chunk = b"\x00" * _FRAME
                self._write(chunk)
                sent += len(chunk)
        except Exception as exc:  # noqa: BLE001 — ffmpeg went away (the device vanished, it was killed)
            if not self._stopped:
                self.error = str(exc) if isinstance(exc, SpeechError) else \
                    "playing into %s failed (%s)" % (VOICE_DEVICE, type(exc).__name__)

    #: ffmpeg not taking any audio for this long means the device is stuck: give up instead of hanging.
    STALL_S = 3.0

    def _write(self, chunk: bytes) -> None:
        view, stuck = memoryview(chunk), None
        while view and not self._stopped:
            try:
                n = self._proc.stdin.write(view)
                self._proc.stdin.flush()
            except BlockingIOError as exc:
                n = exc.characters_written or 0
            if n is None:
                n = 0
            if n:
                view, stuck = view[n:], None
                continue
            stuck = self._clock() if stuck is None else stuck
            if self._clock() - stuck > self.STALL_S:
                raise SpeechError("%s is not taking audio" % VOICE_DEVICE)
            self._sleep(0.01)

    def finish(self, timeout: float = 30.0) -> float:
        """No more audio is coming: play what is queued, then close. Seconds of speech played."""
        self._closing = True
        if self._thread is not None:
            self._thread.join(self.backlog_seconds() + timeout)
        self._shutdown(kill=bool(self._thread and self._thread.is_alive()))
        return self.spoken_seconds()

    def stop(self) -> float:
        """Silence now."""
        self._stopped = True
        self._shutdown(kill=True)
        return self.spoken_seconds()

    def _shutdown(self, kill: bool) -> None:
        self._stopped = True
        proc = self._proc
        if proc is None:
            return
        try:
            if kill:
                proc.kill()
            else:
                proc.stdin.close()
            proc.wait(timeout=5)
        except Exception:  # noqa: BLE001
            try:
                proc.kill()
            except Exception:  # noqa: BLE001
                pass


# ── the joins between passages ──────────────────────────────────────────────
#
# Every synthesis request comes back with the engine's own silence before and after the words, so
# sentences spoken as separate requests used to be separated by that silence twice over (plus any wait
# for the next request), which broke the cadence of a sentence. The edges are trimmed to a short margin
# and ONE natural pause is put between passages: a breath at a sentence end, less at a clause.

#: A sample quieter than this (about -54 dBFS) is silence for trimming.
TRIM_THRESHOLD = 64
#: Kept before the first sound of a passage (consonant onsets are never cut) — longer for the first
#: passage of an answer, so the meeting's own noise gate does not clip the first word.
KEEP_LEAD_S = 0.03
KEEP_LEAD_FIRST_S = 0.15
#: Kept after the last sound of a passage (the decay of the last word).
KEEP_TRAIL_S = 0.06
#: The pause put between two passages: after a sentence end, and after a clause.
PAUSE_SENTENCE_S = 0.16
PAUSE_CLAUSE_S = 0.08
TRIM_ENV = "OMNI_MEET_TRIM"


def trimming_enabled(env=None) -> bool:
    return (os.environ if env is None else env).get(TRIM_ENV, "").strip().lower() not in ("off", "0", "false", "no")


def _loud_bounds(pcm: bytes, threshold: int = TRIM_THRESHOLD):
    """(first, last) index of a sample louder than ``threshold`` in s16le ``pcm``, or None."""
    import array
    a = array.array("h")
    a.frombytes(pcm[: len(pcm) // 2 * 2])
    if sys.byteorder != "little":
        a.byteswap()
    first = next((i for i, v in enumerate(a) if v > threshold or v < -threshold), None)
    if first is None:
        return None
    last = next(i for i in range(len(a) - 1, -1, -1) if a[i] > threshold or a[i] < -threshold)
    return first, last


class Trimmer:
    """One passage's streamed audio with its leading and trailing silence cut to a short margin.
    Streaming is kept: sound is handed on as it arrives; only a run of silence is held back until it is
    known whether more sound follows it (then it is kept whole — a pause inside the passage) or not (then
    only ``keep_trail`` of it is). A passage that is silence throughout is handed on unchanged."""

    def __init__(self, keep_lead_s: float = KEEP_LEAD_S, keep_trail_s: float = KEEP_TRAIL_S, threshold: int = TRIM_THRESHOLD):
        self.keep_lead = int(keep_lead_s * SAMPLE_RATE) * 2
        self.keep_trail = int(keep_trail_s * SAMPLE_RATE) * 2
        self.threshold = threshold
        self._started = False
        self._held = bytearray()
        self._all_quiet = bytearray()

    def feed(self, chunk: bytes) -> bytes:
        b = _loud_bounds(chunk, self.threshold)
        if b is None:
            if not self._started:
                self._all_quiet += chunk
            self._held += chunk
            return b""
        first, last = b
        if not self._started:
            self._started = True
            self._all_quiet = bytearray()
            lead = bytes(self._held) + chunk[: first * 2]
            out = lead[-self.keep_lead:] if self.keep_lead else b""
            self._held = bytearray(chunk[(last + 1) * 2:])
            return out + chunk[first * 2:(last + 1) * 2]
        out = bytes(self._held) + chunk[:(last + 1) * 2]
        self._held = bytearray(chunk[(last + 1) * 2:])
        return out

    def end(self) -> bytes:
        if not self._started:
            return bytes(self._all_quiet)
        return bytes(self._held[: self.keep_trail])


def _pause_after(text: str) -> float:
    t = (text or "").rstrip().rstrip("\"')]}”’»")
    return PAUSE_SENTENCE_S if t[-1:] in ".!?…" else PAUSE_CLAUSE_S


# ── fixed lines, synthesized ahead ──────────────────────────────────────────
#
# A short acknowledgement ("One moment.") is fixed text: it is the same every time, so its audio is made
# once per voice (when Omni joins with its voice on) and played from memory, within a fraction of a
# second of the trigger instead of after a synthesis request. Only lines registered here are cached.

FIXED_LINES: set = set()
_FIXED_AUDIO: Dict[Tuple[str, str], bytes] = {}
_FIXED_MAX = 64
_FIXED_LOCK = threading.Lock()


def register_fixed(lines) -> None:
    for line in lines:
        FIXED_LINES.add(" ".join(str(line).split()))


def fixed_audio(label: str, text: str) -> Optional[bytes]:
    with _FIXED_LOCK:
        return _FIXED_AUDIO.get((label, text))


def _keep_fixed(label: str, text: str, pcm: bytes) -> None:
    if not pcm or text not in FIXED_LINES:
        return
    with _FIXED_LOCK:
        if len(_FIXED_AUDIO) >= _FIXED_MAX and (label, text) not in _FIXED_AUDIO:
            _FIXED_AUDIO.pop(next(iter(_FIXED_AUDIO)))
        _FIXED_AUDIO[(label, text)] = pcm


def warm(plan: "voice.Plan", lines, synth: Callable[..., Any] = None) -> int:
    """Make the audio of ``lines`` in the plan's first voice ahead of time. Engine voices only (the Mac's
    own voice and the legacy path are not worth it). Returns how many were made. Never raises."""
    synth = synth or voice.synthesize
    steps = getattr(plan, "steps", None) or []
    if not steps or getattr(steps[0], "kind", "") != "engine":
        return 0
    step, made = steps[0], 0
    register_fixed(lines)
    for line in lines:
        text = " ".join(str(line).split())
        if fixed_audio(step.label, text) is not None:
            continue
        try:
            trim = Trimmer(KEEP_LEAD_FIRST_S) if trimming_enabled() else None
            pcm = b"".join((trim.feed(c) if trim else c) for c in synth(step, text))
            pcm += trim.end() if trim else b""
        except Exception:  # noqa: BLE001 — warming is an optimisation; the line is synthesized when said
            continue
        _keep_fixed(step.label, text, pcm)
        made += 1
    return made


@dataclass
class Spoken:
    """What one answer's speech came to. No field holds anything but the words that were queued."""
    passages: List[str] = field(default_factory=list)      # voiced, in order
    unspoken: List[str] = field(default_factory=list)      # queued but never voiced
    seconds: float = 0.0
    stopped: Optional[str] = None                          # why it stopped early (a gate's answer, "stop")
    error: Optional[str] = None                            # no voice at all / the audio path failed
    voices: List[str] = field(default_factory=list)        # step labels that spoke, in order
    fallbacks: List[str] = field(default_factory=list)     # why a step was left
    cut: bool = False                                      # a passage was cut off part-way
    first_audio_at: Optional[float] = None                 # Player's clock
    first_synth_ms: Optional[int] = None                   # request → first audio of the first passage

    @property
    def text(self) -> str:
        return " ".join(self.passages)


class Speaker:
    """Checked passages in, speech out. One per answer."""

    #: Synthesis runs at most this far ahead of what is being heard, so a passage is gated shortly
    #: before it is voiced even when the engine renders many times faster than real time.
    LOOKAHEAD_S = 1.5
    #: An engine that renders at about real time (Prism marks it with ``clauseChars``) needs a longer
    #: head start, or the next passage is not ready when the current one ends.
    SLOW_LOOKAHEAD_S = 4.0
    #: While audio is still playing, the next passage is not taken until either enough sentences are
    #: ready to fill the engine's pack size, the answer is complete, or only this much audio is left —
    #: so one synthesis carries several sentences (their intonation runs on) without ever leaving a gap.
    #: A fast engine's first audio arrives in about 0.1 s; this leaves room for a slower answer.
    MIN_LEAD_S = 0.7

    def __init__(self, meeting_dir: Path, plan: Optional[voice.Plan] = None, gate: Optional[Callable[[str], Optional[str]]] = None,
                 player: Optional[Any] = None, synth: Callable[..., Any] = None, clock=time.monotonic, sleep=time.sleep):
        self.plan = plan or voice.plan()
        self.gate = gate
        self.player = player or Player(Path(meeting_dir))
        self._synth = synth or voice.synthesize
        self._clock, self._sleep = clock, sleep
        self._cond = threading.Condition()
        self._queue: List[passages.Passage] = []
        self._closed = False
        self._step = 0
        self._thread: Optional[threading.Thread] = None
        self._last_voiced: Optional[str] = None
        self.result = Spoken()

    def start(self) -> None:
        """Open the audio path now (before there is anything to say), so its start-up is not waited for
        when the first sentence arrives."""
        self.player.start()
        self._thread = threading.Thread(target=self._run, name="omni-meet-speaker", daemon=True)
        self._thread.start()

    def say(self, text: str, joins: bool = True) -> None:
        text = " ".join((text or "").split())
        if not text:
            return
        with self._cond:
            if self._closed or self.result.stopped or self.result.error:
                self.result.unspoken.append(text)
                return
            self._queue.append(passages.Passage(text, joins))
            self._cond.notify_all()

    def stop(self, reason: str) -> None:
        with self._cond:
            if not self.result.stopped:
                self.result.stopped = reason
            self._cond.notify_all()
        self.player.stop()

    @property
    def halted(self) -> bool:
        return bool(self.result.stopped or self.result.error)

    def spoke_anything(self) -> bool:
        return bool(self.result.passages)

    @property
    def speaking(self) -> bool:
        """Whether any of this answer has reached the microphone yet."""
        return getattr(self.player, "first_audio_at", None) is not None

    def finish(self, timeout: float = 240.0) -> Spoken:
        with self._cond:
            self._closed = True
            self._cond.notify_all()
        if self._thread is not None:
            self._thread.join(timeout)
            if self._thread.is_alive():
                self.stop("speech did not finish in time")
        with self._cond:
            self.result.unspoken += [p.text for p in self._queue]
            self._queue.clear()
        self.result.seconds = self.player.stop() if self.halted else self.player.finish()
        if getattr(self.player, "error", None) and not self.result.error:
            self.result.error = self.player.error
        self.result.first_audio_at = getattr(self.player, "first_audio_at", None)
        return self.result

    # ── the worker ──
    def _run(self) -> None:
        while True:
            with self._cond:
                while not self._queue and not self._closed and not self.halted:
                    self._cond.wait(0.25)
                if self.halted or not self._queue:
                    return
            while not self.halted:
                if getattr(self.player, "error", None):         # the device stopped taking audio: do not wait on it
                    with self._cond:
                        self.result.error = self.player.error
                        self._cond.notify_all()
                    return
                backlog = self.player.backlog_seconds()
                if backlog > self._lookahead() or (backlog > self.MIN_LEAD_S and self._worth_waiting()):
                    self._sleep(0.03)
                    continue
                break
            with self._cond:
                if self.halted or not self._queue:
                    continue
                step = self.plan.steps[min(self._step, len(self.plan.steps) - 1)] if self.plan.steps else None
                passage = passages.pack(self._queue, step.limits.clean().pack_chars if step else 300)
            why = None
            try:
                why = self.gate(passage.text) if self.gate else None
            except Exception as exc:  # noqa: BLE001 — a gate that cannot answer is a no
                why = "the speech check failed (%s)" % type(exc).__name__
            if why:
                with self._cond:
                    self.result.unspoken.append(passage.text)
                self.stop(why)
                return
            try:
                self._voice(passage.text)
            except Exception as exc:  # noqa: BLE001 — the audio path itself failed
                with self._cond:
                    self.result.unspoken.append(passage.text)
                    self.result.error = self.result.error or str(exc)[:200]
                    self._cond.notify_all()
                return

    def _step_now(self):
        steps = self.plan.steps
        return steps[min(self._step, len(steps) - 1)] if steps else None

    def _lookahead(self) -> float:
        step = self._step_now()
        return self.SLOW_LOOKAHEAD_S if step is not None and step.limits.clause_chars else self.LOOKAHEAD_S

    def _worth_waiting(self) -> bool:
        """Audio is still playing: is it worth waiting for more of the answer before the next synthesis?
        Only for an engine that renders fast (a real-time one needs its head start), only while the answer
        is still being written, and only while what is ready would not fill a synthesis anyway."""
        step = self._step_now()
        if step is None or step.limits.clause_chars:
            return False
        with self._cond:
            if self._closed or not self._queue or not self._queue[0].joins:
                return False
            return passages.ready_chars(self._queue) < step.limits.clean().pack_chars

    def _voice(self, text: str) -> None:
        steps = self.plan.steps
        trim_on = trimming_enabled()
        first_of_answer = self._last_voiced is None
        # One natural pause between passages (the engine's own edge silence is trimmed below). Only while
        # audio is still queued: after an underrun the silence is already there.
        if trim_on and self._last_voiced is not None and self.player.backlog_seconds() > 0:
            self.player.write(b"\x00\x00" * int(_pause_after(self._last_voiced) * SAMPLE_RATE))
        while self._step < len(steps):
            step = steps[self._step]
            limit = step.limits.clean().max_chars
            pieces = [text] if len(text) <= limit else passages.split_words(text, limit)
            heard = False
            asked = self._clock()
            cached = fixed_audio(step.label, text) if text in FIXED_LINES else None
            if cached is not None:
                if self.halted:
                    return
                if self.result.first_synth_ms is None:
                    self.result.first_synth_ms = 0
                self.player.write(cached)
                self._done_voicing(text, step)
                return
            kept = bytearray() if text in FIXED_LINES else None
            try:
                for piece in pieces:
                    trim = Trimmer(KEEP_LEAD_FIRST_S if first_of_answer else KEEP_LEAD_S) if trim_on else None
                    for chunk in self._synth(step, piece):
                        if self.halted:
                            return
                        if not heard and self.result.first_synth_ms is None:
                            self.result.first_synth_ms = int((self._clock() - asked) * 1000)
                        heard = True
                        out = trim.feed(chunk) if trim else chunk
                        if out:
                            self.player.write(out)
                            if kept is not None:
                                kept += out
                    tail = trim.end() if trim else b""
                    if tail and not self.halted:
                        self.player.write(tail)
                        if kept is not None:
                            kept += tail
                    first_of_answer = False
                if kept is not None and heard and len(pieces) == 1:
                    _keep_fixed(step.label, text, bytes(kept))
            except voice.VoiceUnavailable as exc:
                self.result.fallbacks.append(str(exc)[:160])
                self._step += 1
                if not heard:
                    continue                 # nothing of this passage was heard: the next voice says it
                self.result.cut = True
            except voice.VoiceCut as exc:
                self.result.fallbacks.append(str(exc)[:160])
                self._step += 1
                self.result.cut = True
            self._done_voicing(text, step)
            return
        with self._cond:
            self.result.unspoken.append(text)
            self.result.error = "no voice engine answered"
            self._cond.notify_all()

    def _done_voicing(self, text: str, step) -> None:
        self._last_voiced = text
        with self._cond:
            self.result.passages.append(text)
            if step.label not in self.result.voices:
                self.result.voices.append(step.label)


def speak(meeting_dir: Path, text: str, plan: Optional[voice.Plan] = None,
          gate: Optional[Callable[[str], Optional[str]]] = None) -> Spoken:
    """Speak one finished text in the Omni voice, passage by passage."""
    speaker = Speaker(Path(meeting_dir), plan or voice.plan(), gate)
    speaker.start()
    packer = passages.Packer(speaker.plan.limits)
    for p in packer.feed(text) + packer.flush():
        speaker.say(p.text, p.joins)
    return speaker.finish()


def say(meeting_dir: Path, text: str) -> float:
    """Speak ``text`` now; seconds of speech. Raises SpeechError when nothing, or not all of it, was said."""
    res = speak(Path(meeting_dir), text)
    if res.error or res.stopped or res.unspoken or not res.passages:
        raise SpeechError(res.error or res.stopped or "nothing was spoken")
    return res.seconds
