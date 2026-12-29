"""Omni's meeting voice IS the Omni voice: the engine and voice the owner chose in the Omni app.

By reference, not by copy. Before each answer the plugin reads the owner's setting from Prism
(``GET /api/omni/hooks/voice``: the choice, its fallback chain, and each engine's passage limits), and
Prism makes the audio (``POST /api/omni/hooks/voice/synthesis``). So:

* changing "Omni voice is powered by…" in the app changes the meeting voice at the next answer;
* nothing about the engines is configured here, and no Hermes ``tts.*`` setting is involved;
* the engines' addresses and tokens stay in Prism. This plugin holds only the loopback service token the
  gateway already has for every other hook (``hooks.py``); an Omni turn never sees it (the guard's
  sandbox passes no credential, and a turn has no tool that reaches this module);
* nothing here can change the setting: Prism takes a change only from the owner's signed-in device.

The fallback order is the app's: the chosen engine, then every other engine in Prism's configured order
(its default voice), then a local last resort — the Mac's own voice (``say``), the meeting's equivalent
of "Apple on the device". When Prism's voice hook is not there at all (an older Prism, or Prism down),
the step before the last resort is Hermes' own text-to-speech, which is what meetings used before
2026-12-08; it is never used while Prism answers, so a meeting never speaks in a second voice by accident.

Audio is mono s16le at 24 kHz everywhere after this module (``speech.SAMPLE_RATE``).
"""

from __future__ import annotations

import io
import logging
import os
import subprocess
import tempfile
import wave
from dataclasses import dataclass, field
from typing import Any, Callable, Dict, Iterator, List, Optional

from . import hooks, passages

logger = logging.getLogger(__name__)

SAMPLE_RATE = 24000
#: Audio is handed on in pieces of this size (50 ms), so playing can start on the first one.
CHUNK_BYTES = SAMPLE_RATE * 2 // 20
#: The Mac's own voice takes text of any length; passages for it are kept short so speech starts soon.
APPLE_LIMITS = passages.Limits(max_chars=300, pack_chars=160, clause_chars=None)
LEGACY_LIMITS = passages.Limits(max_chars=600, pack_chars=240, clause_chars=None)


class VoiceUnavailable(RuntimeError):
    """This step produced no audio (nothing was heard): the next step of the chain may speak the passage."""


class VoiceCut(RuntimeError):
    """This step failed after some of the passage was already heard: the passage is not repeated."""


@dataclass(frozen=True)
class Step:
    kind: str                               # "engine" | "legacy" | "apple"
    engine_id: str = ""
    voice_id: str = ""
    name: str = ""
    limits: passages.Limits = field(default_factory=passages.Limits)
    streams: bool = False
    sample_rate: int = SAMPLE_RATE

    @property
    def label(self) -> str:
        """For logs and for the owner: ids from configuration, never content."""
        if self.kind == "engine":
            return "%s/%s" % (self.engine_id, self.voice_id)
        return "the Mac's own voice" if self.kind == "apple" else "Hermes text-to-speech"


@dataclass(frozen=True)
class Plan:
    steps: List[Step]
    #: "prism" = the owner's setting was read; "fallback" = Prism's voice hook did not answer.
    source: str = "prism"
    #: True when the owner chose the first step himself; False when it is Prism's default.
    chosen: bool = False

    @property
    def limits(self) -> passages.Limits:
        return self.steps[0].limits if self.steps else passages.Limits()


def _int(v: Any, default: int) -> int:
    return v if isinstance(v, int) and not isinstance(v, bool) and v > 0 else default


def plan_from(status: int, body: Optional[Dict[str, Any]]) -> Plan:
    """The speaking plan from Prism's answer. Anything unreadable is treated as "no hook"."""
    apple = Step("apple", name="Mac voice", limits=APPLE_LIMITS)
    setting = (body or {}).get("omniVoice") if status == 200 else None
    engines = (body or {}).get("engines") if status == 200 else None
    if not isinstance(setting, dict) or not isinstance(setting.get("chain"), list):
        return Plan([Step("legacy", name="Hermes TTS", limits=LEGACY_LIMITS), apple], source="fallback")
    catalog = {str(e.get("id")): e for e in (engines if isinstance(engines, list) else []) if isinstance(e, dict)}
    steps: List[Step] = []
    for raw in setting["chain"]:
        if not isinstance(raw, dict) or raw.get("kind") != "engine":
            continue
        eid, vid = raw.get("engineID"), raw.get("voiceID")
        if not (isinstance(eid, str) and isinstance(vid, str) and eid and vid):
            continue
        e = catalog.get(eid, {})
        mx = _int(e.get("maxCharacters"), 300)
        clause = e.get("clauseChars")
        steps.append(Step("engine", eid, vid, str(e.get("name") or eid)[:40],
                          passages.Limits(mx, _int(e.get("packChars"), mx), clause if _int(clause, 0) else None).clean(),
                          e.get("streams") is True, _int(e.get("sampleRate"), SAMPLE_RATE)))
    return Plan(steps + [apple], source="prism", chosen=setting.get("chosen") is True)


def plan(read: Callable[[], Any] = hooks.voice_setting) -> Plan:
    """Read the owner's Omni voice now. Never raises; never cached across answers."""
    try:
        status, body = read()
    except Exception as exc:  # noqa: BLE001
        logger.warning("omni-meet: could not read the Omni voice setting (%s)", type(exc).__name__)
        status, body = 0, None
    return plan_from(status, body)


# ── audio ───────────────────────────────────────────────────────────────────

def _chunks(pcm: bytes) -> Iterator[bytes]:
    for i in range(0, len(pcm), CHUNK_BYTES):
        yield pcm[i:i + CHUNK_BYTES]


def _ffmpeg() -> str:
    from . import speech
    return speech.ffmpeg()


def to_pcm(audio: bytes, pcm_rate: Optional[int] = None, run=subprocess.run) -> bytes:
    """Any audio (a file's bytes, or raw mono s16le at ``pcm_rate``) → mono s16le at 24 kHz."""
    src = ["-f", "s16le", "-ar", str(pcm_rate), "-ac", "1"] if pcm_rate else []
    r = run([_ffmpeg(), "-hide_banner", "-loglevel", "error", *src, "-i", "-",
             "-f", "s16le", "-ar", str(SAMPLE_RATE), "-ac", "1", "-"],
            input=audio, capture_output=True, timeout=60)
    if r.returncode != 0 or not r.stdout:
        raise VoiceUnavailable("audio conversion failed")
    return r.stdout


def _engine(step: Step, text: str, open_voice=None) -> Iterator[bytes]:
    status, res = (open_voice or hooks.open_voice)(step.engine_id, step.voice_id, text)
    if res is None:
        raise VoiceUnavailable("%s answered %s" % (step.label, status or "nothing"))
    heard = False
    try:
        ctype = str(res.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        try:
            rate = int(res.headers.get("X-Audio-Sample-Rate") or SAMPLE_RATE)
        except ValueError:
            rate = SAMPLE_RATE
        if ctype == "audio/pcm" and rate == SAMPLE_RATE:
            carry = b""
            while True:
                data = res.read(CHUNK_BYTES)
                if not data:
                    break
                data = carry + data
                carry = data[len(data) - (len(data) % 2):]          # never split a sample
                data = data[:len(data) - len(carry)]
                if data:
                    heard = True
                    yield data
            if not heard:
                raise VoiceUnavailable("%s sent no audio" % step.label)
            return
        # Buffered audio (an engine that does not stream), or PCM at another rate: converted whole.
        audio = res.read(16 * 1024 * 1024)
        if not audio:
            raise VoiceUnavailable("%s sent no audio" % step.label)
        pcm = to_pcm(audio, rate if ctype == "audio/pcm" else None)
        heard = True
        for c in _chunks(pcm):
            yield c
    except (VoiceUnavailable, VoiceCut):
        raise
    except Exception as exc:  # noqa: BLE001 — the connection dropped, a read timed out
        if heard:
            raise VoiceCut("%s stopped mid-passage (%s)" % (step.label, type(exc).__name__)) from exc
        raise VoiceUnavailable("%s failed (%s)" % (step.label, type(exc).__name__)) from exc
    finally:
        try:
            res.close()
        except Exception:  # noqa: BLE001
            pass


def _legacy(text: str) -> Iterator[bytes]:
    from . import speech
    try:
        paths = speech.synthesize(text)
    except Exception as exc:  # noqa: BLE001
        raise VoiceUnavailable("Hermes text-to-speech failed (%s)" % type(exc).__name__) from exc
    try:
        pcm = speech.files_to_pcm(paths)
    except Exception as exc:  # noqa: BLE001
        raise VoiceUnavailable("audio conversion failed") from exc
    finally:
        for p in paths:
            try:
                os.unlink(p)
            except OSError:
                pass
    for c in _chunks(pcm):
        yield c


SAY = "/usr/bin/say"


def _apple(text: str, run=subprocess.run) -> Iterator[bytes]:
    """The Mac's own voice. The words go in on stdin (never argv) and the audio comes back as a file in a
    private temporary folder that is removed at once."""
    if not os.access(SAY, os.X_OK):
        raise VoiceUnavailable("this Mac has no built-in voice")
    with tempfile.TemporaryDirectory(prefix="omni-meet-say-") as d:
        out = os.path.join(d, "line.wav")
        try:
            r = run([SAY, "-f", "-", "-o", out, "--file-format=WAVE", "--data-format=LEI16@%d" % SAMPLE_RATE],
                    input=text.encode("utf-8"), capture_output=True, timeout=60)
            if r.returncode != 0:
                raise VoiceUnavailable("the Mac's own voice failed")
            with open(out, "rb") as f:
                data = f.read()
        except VoiceUnavailable:
            raise
        except Exception as exc:  # noqa: BLE001
            raise VoiceUnavailable("the Mac's own voice failed (%s)" % type(exc).__name__) from exc
    try:
        with wave.open(io.BytesIO(data), "rb") as w:
            ok = w.getnchannels() == 1 and w.getsampwidth() == 2 and w.getframerate() == SAMPLE_RATE
            pcm = w.readframes(w.getnframes()) if ok else b""
    except Exception:  # noqa: BLE001 — `say` writes a header some readers refuse: let ffmpeg read it
        pcm = b""
    if not pcm:
        pcm = to_pcm(data)
    for c in _chunks(pcm):
        yield c


def synthesize(step: Step, text: str) -> Iterator[bytes]:
    """``text`` as 24 kHz mono s16le, in pieces, from one step of the plan. Raises VoiceUnavailable when
    the step gave nothing (try the next one) and VoiceCut when it stopped part-way."""
    if step.kind == "engine":
        return _engine(step, text)
    if step.kind == "legacy":
        return _legacy(text)
    return _apple(text)
