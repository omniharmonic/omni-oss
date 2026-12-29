"""omni-meet's voice: the Omni voice Alex chose, spoken while the answer is still being written.

Offline: no browser, no Google, no model, no network, no audio device, no speech engine. The speech
engine is a fake that streams bytes; the audio sink is a fake that records what it was handed.

    python3 -m unittest tests.test_omni_meet_voice -v
"""

from __future__ import annotations

import importlib.util
import json
import os
import sys
import tempfile
import threading
import time
import types
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
PLUGIN = ROOT / "hermes/plugins/omni-meet"
PKG = "omni_meet_voice_under_test"


def load():
    for n in [n for n in sys.modules if n == PKG or n.startswith(PKG + ".")]:
        del sys.modules[n]
    spec = importlib.util.spec_from_file_location(PKG, PLUGIN / "__init__.py", submodule_search_locations=[str(PLUGIN)])
    mod = importlib.util.module_from_spec(spec)
    sys.modules[PKG] = mod
    spec.loader.exec_module(mod)
    return mod


load()
from omni_meet_voice_under_test import (  # noqa: E402
    assistant, bot_launcher, chat, conductor, hooks, meetbot, passages, rules, speech, store, tools, voice)

sys.path.insert(0, str(Path(__file__).resolve().parent))
import omni_meet_fakes as fakes  # noqa: E402

SETTING = {
    "omniVoice": {"engineID": "phonon", "voiceID": "hadley", "chosen": True, "updatedAt": "2026-12-07T00:00:00Z",
                  "chain": [{"kind": "engine", "engineID": "phonon", "voiceID": "hadley"},
                            {"kind": "engine", "engineID": "omni-voice", "voiceID": "tara"},
                            {"kind": "engine", "engineID": "kokoro-local", "voiceID": "af_heart"},
                            {"kind": "apple"}]},
    "engines": [
        {"id": "omni-voice", "name": "Orpheus", "defaultVoiceID": "tara", "maxCharacters": 300, "packChars": 120,
         "clauseChars": 60, "streams": True, "sampleRate": 24000, "contentType": "audio/mpeg"},
        {"id": "phonon", "name": "Phonon", "defaultVoiceID": "hadley", "maxCharacters": 600, "packChars": 400,
         "clauseChars": None, "streams": True, "sampleRate": 24000, "contentType": "audio/wav"},
        {"id": "kokoro-local", "name": "Kokoro", "defaultVoiceID": "af_heart", "maxCharacters": 160, "packChars": 160,
         "clauseChars": None, "streams": False, "sampleRate": 24000, "contentType": "audio/wav"},
    ],
}


def pcm(seconds: float, value: int = 1) -> bytes:
    return bytes([value, 0]) * int(speech.SAMPLE_RATE * seconds)


# ── cutting a reply into passages ───────────────────────────────────────────

class Passages(unittest.TestCase):
    def test_sentences_are_emitted_once_each_as_soon_as_they_are_finished(self):
        s = passages.SentenceStream()
        self.assertEqual(s.feed("Tomorrow looks li"), [])
        self.assertEqual(s.feed("ght. You have"), ["Tomorrow looks light."], "finished = followed by whitespace")
        self.assertEqual(s.feed(" one call at noon"), [])
        self.assertEqual(s.feed("."), [], "the last sentence is not finished until something follows it")
        self.assertEqual(s.flush(), ["You have one call at noon."])
        self.assertEqual(s.flush(), [])

    def test_abbreviations_numbers_and_closers_do_not_end_a_sentence(self):
        text = 'Dr. Lee said it works at 3 p.m. today. Version 2.5 ships; e.g. the fix. "Really?" she asked.\n\n1. First item here. Done!'
        got = passages.SentenceStream().feed(text + " ")
        self.assertEqual(got, ["Dr. Lee said it works at 3 p.m. today.", "Version 2.5 ships; e.g. the fix.", '"Really?"',
                               "she asked.", "1. First item here.", "Done!"])

    def test_the_first_passage_is_short_so_speech_starts_at_once(self):
        p = passages.Packer(passages.Limits(max_chars=600, pack_chars=400))
        long_first = ("Tomorrow, Tuesday, looks light on your primary calendar, aside from one long invitation "
                      "you have not responded to yet. After that the calendar is clear. ")
        got = p.feed(long_first)
        self.assertLessEqual(len(got[0].text), passages.FIRST_MAX_CHARS)
        self.assertEqual(got[0].text, "Tomorrow, Tuesday, looks light on your primary calendar,", "cut at a clause, not mid-phrase")
        self.assertEqual(" ".join(x.text for x in got), " ".join(long_first.split()), "nothing lost, nothing repeated")
        # Only the first: a later long sentence stays whole for an engine that renders fast.
        later = p.feed("Then there is a much longer second thought that simply keeps going, on and on, well past eighty characters. ")
        self.assertEqual(len(later), 1)

    def test_clause_chars_never_cuts_a_sentence_that_fits_the_pack_size(self):
        # Build 43 of the app split every sentence over Orpheus' clauseChars (60) and spoke the pieces
        # alone: choppy. Later passages are whole sentences; only one longer than packChars is cut.
        p = passages.Packer(passages.Limits(max_chars=300, pack_chars=120, clause_chars=60))
        p.feed("Sure. ")
        got = p.feed("After this call the calendar is clear until eleven thirty, when you have a scope call. Short one. ")
        self.assertEqual(got, [passages.Passage("After this call the calendar is clear until eleven thirty, when you have a scope call.", True),
                               passages.Passage("Short one.", True)])
        got = p.feed("After this call the calendar is clear until eleven thirty, when you have a scope call, "
                     "followed right at noon by the stand-up until twelve twenty, which always runs long. ")
        self.assertGreater(len(got), 1, "longer than packChars (120): cut at its clauses")
        self.assertTrue(all(passages.MIN_CLAUSE <= len(x.text) <= 120 for x in got), [x.text for x in got])
        # Breaks are never taken inside a number, a quote, a link or after "e.g.".
        whole = "It moved from 1,250 to 2,400 units, e.g. in March, per \"the long, slow, steady plan\" at www.example.com/a,b"
        self.assertEqual(" ".join(passages.clauses(whole, 40)), whole)
        self.assertNotIn("1,", [c[-2:] for c in passages.clauses(whole, 40)])

    def test_packing_happens_when_the_speaker_takes_the_next_passage(self):
        q = [passages.Passage("One.", True), passages.Passage("Two is here.", True), passages.Passage("a clause,", False),
             passages.Passage("Three.", True)]
        self.assertEqual(passages.pack(q, 400).text, "One. Two is here.")
        self.assertEqual(passages.pack(q, 400), passages.Passage("a clause,", False), "a clause chunk is spoken alone")
        self.assertEqual(passages.pack(q, 400).text, "Three.")
        q = [passages.Passage("x" * 30, True), passages.Passage("y" * 30, True)]
        self.assertEqual(passages.pack(q, 40).text, "x" * 30, "never past the engine's pack size")

    def test_nothing_is_longer_than_the_engine_takes(self):
        p = passages.Packer(passages.Limits(max_chars=40, pack_chars=40))
        got = p.feed("word " * 60 + ". ")
        self.assertTrue(all(len(x.text) <= 40 for x in got))
        self.assertEqual(passages.split_words("a" * 95, 40), ["a" * 40, "a" * 40, "a" * 15])

    def test_the_text_before_a_tool_call_is_a_whole_thought(self):
        p = passages.Packer()
        self.assertEqual(p.feed("Let me check your calendar."), [])
        self.assertEqual([x.text for x in p.flush()], ["Let me check your calendar."])
        self.assertEqual([x.text for x in p.feed("Tomorrow is clear. ")], ["Tomorrow is clear."])


# ── which voice: the owner's setting, by reference ──────────────────────────

class Plan(unittest.TestCase):
    def test_the_plan_is_the_owners_chain_with_each_engines_own_limits(self):
        plan = voice.plan(lambda: (200, SETTING))
        self.assertEqual([s.label for s in plan.steps],
                         ["phonon/hadley", "omni-voice/tara", "kokoro-local/af_heart", "the Mac's own voice"])
        self.assertEqual((plan.source, plan.chosen), ("prism", True))
        self.assertEqual(plan.limits, passages.Limits(600, 400, None))
        self.assertEqual(plan.steps[1].limits, passages.Limits(300, 120, 60), "the limits the app uses for that engine")
        self.assertEqual((plan.steps[0].streams, plan.steps[2].streams), (True, False))

    def test_changing_the_setting_in_the_app_changes_the_next_answer(self):
        answers = [SETTING, dict(SETTING, omniVoice=dict(SETTING["omniVoice"], engineID="omni-voice", voiceID="tara", chain=[
            {"kind": "engine", "engineID": "omni-voice", "voiceID": "tara"},
            {"kind": "engine", "engineID": "phonon", "voiceID": "hadley"}, {"kind": "apple"}]))]
        read = lambda: (200, answers.pop(0))
        self.assertEqual(voice.plan(read).steps[0].label, "phonon/hadley")
        self.assertEqual(voice.plan(read).steps[0].label, "omni-voice/tara", "read again for every answer, never cached")

    def test_without_prisms_voice_hook_meetings_keep_working_and_never_mix_voices(self):
        for status, body in ((0, None), (404, {"error": "not_found"}), (200, {"nope": 1}), (200, {"omniVoice": {"chain": "x"}})):
            plan = voice.plan(lambda: (status, body))
            self.assertEqual([s.kind for s in plan.steps], ["legacy", "apple"], (status, body))
            self.assertEqual(plan.source, "fallback")
        self.assertNotIn("legacy", [s.kind for s in voice.plan(lambda: (200, SETTING)).steps],
                         "while Prism answers, Hermes' own TTS (another voice) is never a step")
        boom = lambda: (_ for _ in ()).throw(OSError("down"))
        self.assertEqual(voice.plan(boom).source, "fallback")

    def test_an_engine_missing_from_the_catalog_gets_safe_limits(self):
        body = dict(SETTING, engines=[])
        plan = voice.plan(lambda: (200, body))
        self.assertEqual(plan.steps[0].limits, passages.Limits(300, 300, None))

    def test_the_plugin_can_read_the_setting_and_ask_for_speech_but_never_change_the_setting(self):
        calls = []
        with patch.object(hooks, "call", lambda method, path, body=None, timeout=5: calls.append((method, path, body)) or (200, SETTING)):
            self.assertEqual(hooks.voice_setting(), (200, SETTING))
        self.assertEqual(calls, [("GET", "/api/omni/hooks/voice", None)])
        for name in ("hooks.py", "voice.py", "speech.py", "conductor.py"):
            src = (PLUGIN / name).read_text()
            self.assertNotIn("/voice/setting", src, "%s must not know the route that changes the voice" % name)
            self.assertNotRegex(src, r'"PUT"|method="PUT"', name)
        self.assertNotIn("omni_meet_voice", json.dumps([s["name"] for s, _, _ in tools.TOOLS]), "no tool for the voice")

    def test_no_engine_address_or_token_is_configured_in_the_plugin(self):
        for name in ("voice.py", "speech.py", "hooks.py"):
            src = (PLUGIN / name).read_text()
            for needle in ("OMNI_TTS", "ts.net", "/tts/v1", "audio/speech", "api_key"):
                self.assertNotIn(needle, src, "%s: the engines' addresses and tokens stay in Prism" % name)
        with patch.dict(os.environ, {"OMNI_SERVICE_TOKEN": "", "OMNI_GATEWAY_URL": "http://127.0.0.1:8787"}):
            self.assertEqual(hooks.open_voice("phonon", "hadley", "Hello."), (0, None), "no token: nothing is sent")
        with patch.dict(os.environ, {"OMNI_SERVICE_TOKEN": "t" * 24, "OMNI_GATEWAY_URL": "https://example.com"}):
            self.assertEqual(hooks.open_voice("phonon", "hadley", "Hello."), (0, None), "loopback only")


class FakeResponse:
    def __init__(self, chunks, ctype="audio/pcm", rate="24000", fail_after=None):
        self.chunks, self.fail_after, self.reads, self.closed = list(chunks), fail_after, 0, False
        self.headers = {"Content-Type": ctype, "X-Audio-Sample-Rate": rate}

    def read(self, n=-1):
        if self.fail_after is not None and self.reads >= self.fail_after:
            raise ConnectionResetError("dropped")
        self.reads += 1
        return self.chunks.pop(0) if self.chunks else b""

    def close(self):
        self.closed = True


class Engine(unittest.TestCase):
    STEP = voice.Step("engine", "phonon", "hadley", "Phonon", passages.Limits(600, 400), True)

    def test_streamed_pcm_is_handed_on_as_it_arrives_and_never_splits_a_sample(self):
        res = FakeResponse([b"\x01\x00\x02", b"\x00\x03\x00"])
        asked = []
        got = list(voice._engine(self.STEP, "Hello.", lambda e, v, t: asked.append((e, v, t)) or (200, res)))
        self.assertEqual(asked, [("phonon", "hadley", "Hello.")], "the owner's engine and voice, the passage only")
        self.assertEqual(got, [b"\x01\x00", b"\x02\x00\x03\x00"])
        self.assertTrue(res.closed)

    def test_no_audio_means_the_next_voice_may_say_it_and_a_drop_part_way_is_a_cut(self):
        for status in (0, 400, 429, 503, 504):
            with self.assertRaises(voice.VoiceUnavailable):
                list(voice._engine(self.STEP, "Hello.", lambda e, v, t: (status, None)))
        with self.assertRaises(voice.VoiceUnavailable):
            list(voice._engine(self.STEP, "Hello.", lambda e, v, t: (200, FakeResponse([]))))
        with self.assertRaises(voice.VoiceUnavailable):
            list(voice._engine(self.STEP, "Hello.", lambda e, v, t: (200, FakeResponse([b"\x01\x00"], fail_after=0))))
        heard = []
        with self.assertRaises(voice.VoiceCut):
            for c in voice._engine(self.STEP, "Hello.", lambda e, v, t: (200, FakeResponse([b"\x01\x00", b"\x02\x00"], fail_after=1))):
                heard.append(c)
        self.assertEqual(heard, [b"\x01\x00"])

    def test_buffered_audio_and_other_rates_are_converted_whole(self):
        seen = []
        with patch.object(voice, "to_pcm", lambda audio, rate=None: seen.append((audio, rate)) or pcm(0.1)):
            wav = list(voice._engine(self.STEP, "Hi.", lambda e, v, t: (200, FakeResponse([b"RIFFdata"], ctype="audio/wav"))))
            slow = list(voice._engine(self.STEP, "Hi.", lambda e, v, t: (200, FakeResponse([b"\x01\x00"], rate="16000"))))
        self.assertEqual(seen, [(b"RIFFdata", None), (b"\x01\x00", 16000)])
        self.assertEqual(b"".join(wav), pcm(0.1))
        self.assertEqual(b"".join(slow), pcm(0.1))

    def test_the_macs_own_voice_gets_the_words_on_stdin_never_in_argv(self):
        calls = []

        def run(argv, input=None, **kw):
            calls.append((argv, input))
            out = argv[argv.index("-o") + 1]
            import wave
            with wave.open(out, "wb") as w:
                w.setnchannels(1), w.setsampwidth(2), w.setframerate(speech.SAMPLE_RATE)
                w.writeframes(pcm(0.2, 7))
            return types.SimpleNamespace(returncode=0)
        with patch.object(os, "access", lambda p, m: True):
            got = b"".join(voice._apple("A private sentence.", run=run))
        self.assertEqual(got, pcm(0.2, 7))
        argv, sent = calls[0]
        self.assertNotIn("A private sentence.", " ".join(argv))
        self.assertEqual(sent, b"A private sentence.")
        self.assertFalse(os.path.exists(argv[argv.index("-o") + 1]), "the audio file is removed at once")


# ── the audio sink ──────────────────────────────────────────────────────────

class FakePipe:
    def __init__(self, stall_after=None):
        self.data, self.closed, self.stall_after = bytearray(), False, stall_after

    def write(self, b):
        if self.stall_after is not None and len(self.data) >= self.stall_after:
            raise BlockingIOError(11, "full", 0)
        self.data += bytes(b)
        return len(b)

    def flush(self):
        pass

    def close(self):
        self.closed = True

    def fileno(self):
        raise OSError("not a real pipe")


class FakeProc:
    def __init__(self, stall_after=None):
        self.stdin, self.killed, self.argv = FakePipe(stall_after), False, None

    def kill(self):
        self.killed = True

    def wait(self, timeout=None):
        return 0


class FakeClock:
    """Time that moves only when something sleeps: the player's real-time pacing, instantly."""

    def __init__(self):
        self.t = 100.0

    def __call__(self):
        return self.t

    def sleep(self, s):
        self.t += max(s, 0.001)


class PlayerTests(unittest.TestCase):
    def player(self, stall_after=None, with_voice=True, real_time=False):
        d = Path(tempfile.mkdtemp())
        if with_voice:
            (d / "speaker.pcm").write_bytes(b"")
        self.proc, self.clock = FakeProc(stall_after), FakeClock()

        def popen(argv, **kw):
            self.proc.argv = argv
            return self.proc
        if real_time:
            return speech.Player(d, popen=popen, device_index=lambda: "3"), d
        return speech.Player(d, popen=popen, device_index=lambda: "3", clock=self.clock, sleep=self.clock.sleep), d

    def test_no_voice_path_no_audio(self):
        p, _ = self.player(with_voice=False)
        with self.assertRaisesRegex(speech.SpeechError, "no voice in this meeting"):
            p.start()

    def test_audio_is_paced_at_real_time_with_silence_before_between_and_after(self):
        p, d = self.player()
        p.start()
        self.assertEqual(self.proc.argv[self.proc.argv.index("-audio_device_index") + 1], "3")
        self.assertIn("audiotoolbox", self.proc.argv)
        time.sleep(0.05)                      # the feeder runs on its own thread, against the fake clock
        p.write(pcm(0.5, 1))
        while p.backlog_seconds() > 0:
            time.sleep(0.005)
        gap_at = len(self.proc.stdin.data)
        time.sleep(0.05)
        p.write(pcm(0.5, 2))
        seconds = p.finish()
        data = bytes(self.proc.stdin.data)
        self.assertAlmostEqual(seconds, 1.0, places=2)
        real = data.replace(b"\x00\x00", b"")
        self.assertEqual(real.count(b"\x01\x00") * 2 + real.count(b"\x02\x00") * 2, len(pcm(1.0)), "every sample, once")
        self.assertLess(data.find(b"\x01\x00"), data.find(b"\x02\x00"))
        self.assertTrue(data.startswith(b"\x00\x00"), "the device is fed from the moment it opens")
        self.assertGreater(len(data), gap_at, "and it is never left without audio between passages")
        self.assertTrue(data.endswith(b"\x00" * 960), "a short tail so the last word is not clipped")
        self.assertTrue(self.proc.stdin.closed)
        self.assertIsNone(p.error)
        self.assertEqual((d / "speaker.pcm").stat().st_size, 0, "the stalled relay file is still never fed")
        # Paced: the fake clock moved about as far as the audio is long (plus the lead and the tail).
        self.assertGreater(self.clock.t - 100.0, 1.0)

    def test_stop_is_immediate_and_what_was_not_due_is_never_played(self):
        p, _ = self.player(real_time=True)
        p.start()
        p.write(pcm(30.0))
        time.sleep(0.1)
        said = p.stop()
        self.assertTrue(self.proc.killed)
        self.assertLess(said, 1.0, "paced at real time: thirty queued seconds are not thirty played seconds")
        self.assertLess(len(self.proc.stdin.data) / speech.BYTES_PER_SECOND, 1.0)

    def test_a_device_that_stops_taking_audio_is_an_error_not_a_hang(self):
        p, _ = self.player(stall_after=4800)
        p.start()
        deadline = time.time() + 3
        while not p.error and time.time() < deadline:
            time.sleep(0.01)
        self.assertIn("not taking audio", p.error or "")
        p.finish(timeout=1)
        with self.assertRaises(speech.SpeechError):
            p.write(pcm(0.1))


# ── the speaker: checked passages in, speech out ────────────────────────────

class FakeSink:
    """A Player that plays instantly (or holds a backlog when told to)."""

    def __init__(self):
        self.audio, self.started, self.stopped, self.finished, self.backlog, self.error = [], False, False, False, 0.0, None
        self.first_audio_at = None

    def start(self):
        self.started = True

    def write(self, chunk):
        if self.first_audio_at is None:
            self.first_audio_at = time.monotonic()
        self.audio.append(chunk)

    def backlog_seconds(self):
        return self.backlog

    def finish(self, timeout=30.0):
        self.finished = True
        return len(b"".join(self.audio)) / speech.BYTES_PER_SECOND

    def stop(self):
        self.stopped = True
        return len(b"".join(self.audio)) / speech.BYTES_PER_SECOND


class StreamingTTS:
    """A fake engine: each passage becomes two chunks tagged with the step and the text's length."""

    def __init__(self, unavailable=(), cut=(), gate=None):
        self.calls, self.unavailable, self.cut, self.gate = [], set(unavailable), set(cut), gate

    def __call__(self, step, text):
        self.calls.append((step.label, text))
        if step.label in self.unavailable:
            raise voice.VoiceUnavailable("%s answered 503" % step.label)

        def gen():
            if self.gate is not None:
                self.gate.wait(5)
            yield pcm(0.1, len(self.calls))
            if step.label in self.cut:
                raise voice.VoiceCut("%s stopped mid-passage" % step.label)
            yield pcm(0.1, len(self.calls))
        return gen()


class SpeakerTests(unittest.TestCase):
    def speaker(self, tts=None, gate=None, plan=None):
        self.sink, self.tts = FakeSink(), tts or StreamingTTS()
        sp = speech.Speaker(Path(tempfile.mkdtemp()), plan or voice.plan(lambda: (200, SETTING)), gate, player=self.sink, synth=self.tts)
        sp.start()
        return sp

    def test_speech_starts_on_the_first_passage_while_the_rest_is_still_being_written(self):
        sp = self.speaker()
        self.assertTrue(self.sink.started, "the audio path opens before there is anything to say")
        sp.say("Tomorrow looks light.")
        deadline = time.time() + 2
        while not self.sink.audio and time.time() < deadline:
            time.sleep(0.005)
        self.assertTrue(self.sink.audio, "audio is playing although the answer is not finished")
        self.assertFalse(self.sink.finished)
        sp.say("You have one call at noon.")
        sp.say("Then the stand-up.")
        res = sp.finish()
        self.assertEqual(res.text, "Tomorrow looks light. You have one call at noon. Then the stand-up.")
        self.assertEqual(res.voices, ["phonon/hadley"], "the owner's chosen voice")
        self.assertEqual((res.unspoken, res.stopped, res.error, res.cut), ([], None, None, False))
        self.assertIsNotNone(res.first_synth_ms)
        self.assertTrue(self.sink.finished and not self.sink.stopped)
        self.assertAlmostEqual(res.seconds, 0.2 * len(self.tts.calls), places=2)

    def test_queued_passages_are_packed_to_the_engines_size_and_clause_chunks_are_not(self):
        hold = threading.Event()
        sp = self.speaker(StreamingTTS(gate=hold))
        sp.say("One.")
        time.sleep(0.05)                                  # the first is being synthesized; the rest queue up
        for text, joins in (("Two.", True), ("Three.", True), ("a clause chunk,", False), ("Four.", True)):
            sp.say(text, joins)
        hold.set()
        sp.finish()
        self.assertEqual([t for _, t in self.tts.calls], ["One.", "Two. Three.", "a clause chunk,", "Four."])

    def test_the_fallback_order_is_the_apps_and_a_dead_engine_is_not_asked_again(self):
        sp = self.speaker(StreamingTTS(unavailable={"phonon/hadley", "omni-voice/tara"}))
        sp.say("First.")
        sp.say("Second.", joins=False)
        res = sp.finish()
        self.assertEqual(res.text, "First. Second.")
        self.assertEqual(res.voices, ["kokoro-local/af_heart"])
        self.assertEqual(self.tts.calls, [("phonon/hadley", "First."), ("omni-voice/tara", "First."),
                                          ("kokoro-local/af_heart", "First."), ("kokoro-local/af_heart", "Second.")])
        self.assertEqual(len(res.fallbacks), 2)

    def test_the_last_resort_is_the_macs_own_voice_and_with_nothing_left_it_says_so(self):
        every = {"phonon/hadley", "omni-voice/tara", "kokoro-local/af_heart"}
        res = self.speaker(StreamingTTS(unavailable=every))
        res.say("Hello.")
        out = res.finish()
        self.assertEqual(out.voices, ["the Mac's own voice"])
        sp = self.speaker(StreamingTTS(unavailable=every | {"the Mac's own voice"}))
        sp.say("Hello.", joins=False)
        sp.say("More.", joins=False)
        out = sp.finish()
        self.assertEqual((out.passages, out.error), ([], "no voice engine answered"))
        self.assertEqual(out.unspoken, ["Hello.", "More."])
        self.assertTrue(self.sink.stopped)

    def test_a_passage_cut_part_way_is_not_repeated_and_the_next_voice_carries_on(self):
        sp = self.speaker(StreamingTTS(cut={"phonon/hadley"}))
        sp.say("First.", joins=False)
        sp.say("Second.", joins=False)
        res = sp.finish()
        self.assertEqual([c for c in self.tts.calls], [("phonon/hadley", "First."), ("omni-voice/tara", "Second.")])
        self.assertTrue(res.cut)
        self.assertEqual(res.voices, ["phonon/hadley", "omni-voice/tara"])

    def test_a_passage_longer_than_a_fallback_engine_takes_is_split_for_it(self):
        sp = self.speaker(StreamingTTS(unavailable={"phonon/hadley", "omni-voice/tara"}))
        long = " ".join(["word"] * 60)                     # 299 characters: fine for Phonon, too long for Kokoro (160)
        sp.say(long)
        sp.finish()
        kokoro = [t for label, t in self.tts.calls if label.startswith("kokoro")]
        self.assertGreater(len(kokoro), 1)
        self.assertTrue(all(len(t) <= 160 for t in kokoro))
        self.assertEqual(" ".join(kokoro), long)

    def test_every_passage_is_gated_right_before_it_is_voiced_and_a_no_stops_everything(self):
        asked = []

        def gate(text):
            asked.append(text)
            return "someone else joined the call" if "third" in text else None
        sp = self.speaker(gate=gate)
        for t in ("The first.", "The second.", "The third.", "The fourth."):
            sp.say(t, joins=False)
        res = sp.finish()
        self.assertEqual(asked, ["The first.", "The second.", "The third."], "asked per passage, and never after a no")
        self.assertEqual(res.passages, ["The first.", "The second."])
        self.assertEqual(res.unspoken, ["The third.", "The fourth."], "what failed, and everything after it, is never voiced")
        self.assertEqual(res.stopped, "someone else joined the call")
        self.assertEqual([t for _, t in self.tts.calls], ["The first.", "The second."], "unchecked text is not even synthesized")
        self.assertTrue(self.sink.stopped, "the audio stops at once")
        sp.say("Later.")
        self.assertIn("Later.", sp.result.unspoken)

    def test_a_gate_that_cannot_answer_is_a_no(self):
        sp = self.speaker(gate=lambda t: 1 / 0)
        sp.say("Hello.")
        res = sp.finish()
        self.assertEqual(res.passages, [])
        self.assertIn("speech check failed", res.stopped)

    def test_synthesis_stays_close_to_what_is_being_heard(self):
        sp = self.speaker()
        self.sink.backlog = 30.0                           # plenty already queued for playback
        sp.say("One.", joins=False)
        sp.say("Two.", joins=False)
        time.sleep(0.15)
        self.assertEqual(self.tts.calls, [], "it does not run ahead (so the gate is asked close to the moment)")
        self.sink.backlog = 0.0
        sp.finish()
        self.assertEqual(len(self.tts.calls), 2)
        # An engine that renders at about real time gets a longer head start (still bounded).
        orpheus = dict(SETTING, omniVoice=dict(SETTING["omniVoice"], chain=[
            {"kind": "engine", "engineID": "omni-voice", "voiceID": "tara"}, {"kind": "apple"}]))
        slow = self.speaker(plan=voice.plan(lambda: (200, orpheus)))
        self.sink.backlog = 3.0                            # more than the fast head start, less than the slow one
        slow.say("One.", joins=False)
        slow.say("Two.", joins=False)
        slow.finish(timeout=5)
        self.assertEqual([label for label, _ in self.tts.calls], ["omni-voice/tara", "omni-voice/tara"])
        self.assertLess(speech.Speaker.LOOKAHEAD_S, speech.Speaker.SLOW_LOOKAHEAD_S)
        self.assertLessEqual(speech.Speaker.SLOW_LOOKAHEAD_S, 5.0, "the gate is still asked close to the moment")

    def test_a_dead_audio_path_ends_the_answer_instead_of_waiting_on_it(self):
        sp = self.speaker()
        self.sink.backlog = 30.0
        sp.say("One.", joins=False)
        sp.say("Two.", joins=False)
        time.sleep(0.05)
        self.sink.error = "BlackHole 2ch is not taking audio"
        started = time.time()
        res = sp.finish(timeout=5)
        self.assertLess(time.time() - started, 2)
        self.assertEqual(res.error, "BlackHole 2ch is not taking audio")
        self.assertEqual(res.unspoken, ["One.", "Two."])

    def test_stop_silences_now(self):
        hold = threading.Event()
        sp = self.speaker(StreamingTTS(gate=hold))
        sp.say("A long answer.", joins=False)
        sp.say("More of it.", joins=False)
        time.sleep(0.05)
        sp.stop("you said stop")
        hold.set()
        res = sp.finish()
        self.assertTrue(self.sink.stopped)
        self.assertEqual(res.stopped, "you said stop")
        self.assertIn("More of it.", res.unspoken)

    def test_say_speaks_a_whole_text_in_the_omni_voice_or_fails_loudly(self):
        made, real = [], speech.Speaker

        def make(meeting_dir, plan=None, gate=None, **kw):
            return real(meeting_dir, voice.plan(lambda: (200, SETTING)), gate, player=FakeSink(), synth=made[0])
        made.append(StreamingTTS())
        with patch.object(speech, "Speaker", make):
            self.assertGreater(speech.say(Path(tempfile.mkdtemp()), "Alex is running five minutes late."), 0)
        self.assertEqual(made[0].calls, [("phonon/hadley", "Alex is running five minutes late.")])
        made[0] = StreamingTTS(unavailable={"phonon/hadley", "omni-voice/tara", "kokoro-local/af_heart", "the Mac's own voice"})
        with patch.object(speech, "Speaker", make), self.assertRaises(speech.SpeechError):
            speech.say(Path(tempfile.mkdtemp()), "Hello.")


# ── the turn, read as it is written ─────────────────────────────────────────

class FakeSSE:
    def __init__(self, lines, ctype="text/event-stream", body=None, fail_at=None):
        self.lines, self.headers, self.body, self.fail_at = lines, {"Content-Type": ctype}, body, fail_at

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def __iter__(self):
        for i, line in enumerate(self.lines):
            if self.fail_at is not None and i >= self.fail_at:
                raise ConnectionResetError("dropped")
            yield (line + "\n").encode()

    def read(self):
        return json.dumps(self.body).encode()


def chunk(text=None, finish=None):
    return "data: " + json.dumps({"choices": [{"index": 0, "delta": ({"content": text} if text is not None else {}), "finish_reason": finish}]})


class StreamedTurn(unittest.TestCase):
    def setUp(self):
        p = patch.dict(os.environ, {"API_SERVER_KEY": "k" * 20, "API_SERVER_HOST": "0.0.0.0", "API_SERVER_PORT": "8642"})
        p.start()
        self.addCleanup(p.stop)

    def run_turn(self, resp):
        seen, events = [], []

        def opener(req, timeout=None):
            seen.append(req)
            return resp
        text = assistant.stream_omni("the prompt", "omni-meet-ev1", lambda t: events.append(("text", t)), lambda: events.append(("pause",)),
                                     opener=opener)
        return text, events, seen[0]

    def test_pieces_arrive_as_they_are_written_and_a_tool_start_is_a_pause(self):
        lines = [chunk(), "", ": keepalive", "", chunk("Let me check your calendar."), "",
                 "event: hermes.tool.progress", 'data: {"tool": "terminal", "status": "running"}', "",
                 "event: hermes.status", 'data: {"kind": "wait", "text": "provider"}', "",
                 chunk("Tomorrow "), "", chunk("is clear."), "", chunk(None, "stop"), "", "data: [DONE]", "", chunk("never read")]
        text, events, req = self.run_turn(FakeSSE(lines))
        self.assertEqual(text, "Let me check your calendar.Tomorrow is clear.")
        self.assertEqual(events, [("text", "Let me check your calendar."), ("pause",), ("text", "Tomorrow "), ("text", "is clear.")])
        self.assertEqual(req.full_url, "http://127.0.0.1:8642/v1/chat/completions", "loopback, whatever the bind address")
        self.assertTrue(json.loads(req.data)["stream"])
        self.assertEqual(req.get_header("X-hermes-session-id"), "omni-meet-ev1", "one session per meeting")

    def test_a_failed_turn_is_none_only_when_nothing_was_written(self):
        self.assertIsNone(self.run_turn(FakeSSE([chunk(None, "error"), ""]))[0])
        self.assertIsNone(self.run_turn(FakeSSE([chunk("x")], fail_at=0))[0])
        text, events, _ = self.run_turn(FakeSSE([chunk("Half an"), "", chunk(" answer")], fail_at=2))
        self.assertEqual((text, len(events)), ("Half an", 1), "what was written was already spoken: it is reported, not lost")
        with patch.dict(os.environ, {"API_SERVER_KEY": ""}):
            self.assertIsNone(assistant.stream_omni("p", "s", lambda t: None, opener=lambda *a, **k: 1 / 0))
        self.assertIsNone(assistant.stream_omni("p", "s", lambda t: None, opener=lambda *a, **k: (_ for _ in ()).throw(OSError())))

    def test_a_server_that_does_not_stream_is_read_whole(self):
        body = {"choices": [{"message": {"content": "All in one piece."}}]}
        text, events, _ = self.run_turn(FakeSSE([], ctype="application/json", body=body))
        self.assertEqual((text, events), ("All in one piece.", [("text", "All in one piece.")]))

    def test_a_spoken_turn_is_told_to_speak_and_sees_the_chat(self):
        caps = rules.parse_transcript("[10:00:00] Alex Morgan: Omni, did you see my chat message?")
        typed = rules.parse_chat(json.dumps({"ts": 1000.0, "sender": "Alex Morgan", "text": "@omni the doc is the Q3 plan"}))
        off = assistant.turn_prompt("Sync", caps, "Omni, did you see my chat message?", True, chat=typed, chat_approved=False, meeting="ev1")
        self.assertIn("one sentence at a time", off)
        self.assertIn("before the first tool call", off)
        self.assertIn("Do not load a skill", off, "a greeting does not need a 15,000-character skill first")
        self.assertIn("the doc is the Q3 plan", off, "he can ask aloud about what he typed")
        self.assertIn("Chat replies are NOT approved", off)
        self.assertIn('omni_meet_allow_chat meeting=ev1', off)
        self.assertIn('grants [\\"meet.chat\\"]'.replace("\\", ""), off)
        on = assistant.turn_prompt("Sync", caps, "q", True, chat=typed, chat_approved=True, meeting="ev1")
        self.assertIn("Chat replies are approved", on)
        self.assertNotIn("NOT approved", on)
        typed_turn = assistant.turn_prompt("Sync", caps, "q", True, medium="chat", chat=typed)
        self.assertNotIn("Chat replies are", typed_turn)

    def test_per_passage_checks_catch_what_is_split_across_two_passages(self):
        self.assertEqual(assistant.passage_problems("Thursday is open.", "", True), [])
        self.assertTrue(assistant.passage_problems("The key is sk-live_abcdefghijklmnopqrstuvwxyz", "", True))
        self.assertEqual(assistant.passage_problems("Reach Dana at dana@example.com.", "", True), [], "alone with Alex")
        self.assertTrue(assistant.passage_problems("Reach Dana at dana@example.com.", "", False), "with others present")
        self.assertEqual(assistant.passage_problems("0199 is the extension.", "", False), [])
        self.assertTrue(assistant.passage_problems("0199 is the extension.", "Call her on 303 555", False),
                        "a number split over two passages")
        self.assertEqual(assistant.to_passage("**Thursday** is open. [SILENT] See https://x.example"), "Thursday is open. See")


# ── when Alex has finished speaking ─────────────────────────────────────

class Endpointing(unittest.TestCase):
    def caps(self, *lines):
        return rules.parse_transcript("\n".join("[10:00:%02d] %s: %s" % (s, who, text) for s, who, text in lines))

    def found(self, caps, now, live=None):
        return [u.text for u in rules.addressed_utterances(caps, ["Omni"], 10 * 3600 + now, live=live)]

    def test_with_the_live_signal_the_answer_starts_when_he_stops_not_after_a_fixed_wait(self):
        caps = self.caps((10, "Alex Morgan", "Hey Omni, what is on my calendar tomorrow?"))
        self.assertEqual(self.found(caps, 11), [], "without the signal: the fixed settle time")
        self.assertEqual(self.found(caps, 13), ["Hey Omni, what is on my calendar tomorrow?"])
        quiet = {"alex morgan": (1.3, False)}
        self.assertEqual(self.found(caps, 11, quiet), ["Hey Omni, what is on my calendar tomorrow?"], "he has stopped: go now")
        self.assertEqual(self.found(caps, 10, quiet), ["Hey Omni, what is on my calendar tomorrow?"])

    def test_it_waits_while_he_is_still_talking_however_long_but_not_for_ever(self):
        caps = self.caps((10, "Alex Morgan", "Omni, I have a question about tomorrow."))
        talking, unsent = {"alex morgan": (0.2, False)}, {"alex morgan": (2.0, True)}
        for now in (11, 14, 20, 28):
            self.assertEqual(self.found(caps, now, talking), [], "still talking at +%d s" % (now - 10))
            self.assertEqual(self.found(caps, now, unsent), [], "his last words are not in the transcript yet")
        self.assertEqual(len(self.found(caps, 10 + int(rules.LIVE_MAX_WAIT_SECONDS) + 1, talking)), 1, "a stuck signal cannot silence Omni")
        self.assertEqual(self.found(caps, 14, {"dana": (0.1, True)}), ["Omni, I have a question about tomorrow."],
                         "someone else talking does not hold his request (the fixed settle time applies)")

    def test_the_request_is_everything_he_said_not_only_the_sentence_with_the_name(self):
        caps = self.caps((10, "Alex Morgan", "Omni, I have a question."), (12, "You", "One moment."),
                         (13, "Alex Morgan", "What is on my calendar tomorrow?"), (15, "Dana", "And mine?"),
                         (16, "Alex Morgan", "Never mind that."))
        self.assertEqual(rules.request_text(caps, caps[0], ["Omni"]), "Omni, I have a question. What is on my calendar tomorrow?")

    def test_live_captions_file(self):
        d = tempfile.mkdtemp()
        self.assertIsNone(conductor.live_captions(d), "no file: the fixed wait decides")
        now = time.time()
        Path(d, "omni-live.json").write_text(json.dumps({"at": now - 1.0, "speakers": {
            "Alex Morgan": {"idle_ms": 500, "unsent": False}, "Dana": {"idle_ms": 0, "unsent": True}, "bad": {}}}))
        got = conductor.live_captions(d, now)
        self.assertAlmostEqual(got["alex morgan"][0], 1.5, places=2)
        self.assertEqual((got["alex morgan"][1], got["dana"][1]), (False, True))
        self.assertNotIn("bad", got)
        self.assertIsNone(conductor.live_captions(d, now + 10), "an old signal says nothing about now")
        Path(d, "omni-live.json").write_text(json.dumps({"at": now - 0.05, "speakers": {"Alex Morgan": {"idle_ms": 5000, "unsent": False}}}))
        self.assertTrue(conductor.live_captions(d, now)["alex morgan"][1], "written just before the transcript: not trusted yet")
        Path(d, "omni-live.json").write_text("{nope")
        self.assertIsNone(conductor.live_captions(d, now))

    def test_the_bot_writes_who_is_talking_before_each_drain(self):
        d = tempfile.mkdtemp()
        page = types.SimpleNamespace(evaluate=lambda js: {"Alex Morgan": {"idle_ms": 1600.4, "unsent": False}, 7: {}, "x": "y"}
                                     if js == bot_launcher.CAPTION_LIVE_JS else None)
        k = bot_launcher.CaptionKeeper(types.SimpleNamespace(), clock=lambda: 0.0)
        with patch.dict(os.environ, {"HERMES_MEET_OUT_DIR": d}):
            k.write_live(page)
            self.assertFalse(os.path.exists(Path(d, bot_launcher.CAPTION_LIVE_FILE)), "nothing before captions are on")
            k.on = True
            k.write_live(page)
        data = json.loads(Path(d, bot_launcher.CAPTION_LIVE_FILE).read_text())
        self.assertEqual(data["speakers"], {"Alex Morgan": {"idle_ms": 1600, "unsent": False}})
        self.assertIn("__omniCaptionLive", bot_launcher.OMNI_CAPTION_OBSERVER_JS)
        self.assertIn("STABLE_MS = 1500", bot_launcher.OMNI_CAPTION_OBSERVER_JS)
        self.assertGreaterEqual(1.5, rules.QUIET_SECONDS, "ready as soon as the observer has emitted his last sentence")

    def test_stop_words(self):
        for line in ("Stop.", "Omni, stop.", "Okay, thanks.", "Hold on.", "That's enough, Omni.", "Wait wait wait.",
                     "Omni, never mind, I will look at it myself later on."):
            self.assertTrue(rules.is_stop(line), line)
        for line in ("We should not stop the project just because of one late invoice from them.", "What is next?", "",
                     "I will wait for the board to decide before we commit to anything at all."):
            self.assertFalse(rules.is_stop(line), line)
        caps = self.caps((10, "Alex Morgan", "Stop."), (11, "You", "Stop."), (12, "Dana", "Hold on."))
        self.assertEqual([c.speaker for c in rules.stop_requests(caps, ["Omni"], 0)], ["Dana"])


# ── the conductor: a streamed answer in a meeting ───────────────────────────

class FakeBot:
    def __init__(self, out_dir):
        self.out_dir, self.alive, self.url = str(out_dir), False, None
        self.flags = {}

    def status(self):
        return dict({"ok": True, "alive": self.alive, "url": self.url, "out_dir": self.out_dir}, **self.flags) if self.url else {"ok": False}

    def start(self, url, *, mode, duration_s, guest_name, unmute_audio=False):
        self.alive, self.url, self.flags = True, url, {"in_call": False}
        (Path(self.out_dir) / "transcript.txt").write_text("")
        (Path(self.out_dir) / "speaker.pcm").write_bytes(b"")
        return {"ok": True, "out_dir": self.out_dir}

    def stop(self, reason):
        self.alive = False

    def check(self):
        return []

    def transcript_text(self, out_dir):
        return (Path(out_dir) / "transcript.txt").read_text()


class StreamedMeeting(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="omni-meet-home-")
        self.patch_env({"HERMES_HOME": self.home, "OMNI_MEET_MINUTES": "off", "OMNI_MEET_EARLY_ACK": "off"})
        self.out = Path(tempfile.mkdtemp())
        self.bot = FakeBot(self.out)
        self.sent, self.said, self.prompts, self.reviews, self.speakers = [], [], [], [], []
        self.answer, self.review, self.solo, self.pieces = "Here is the recap.", {"ok": True, "reason": ""}, True, None
        for name in ("status", "start", "stop", "check", "transcript_text"):
            self.patch(meetbot, name, getattr(self.bot, name))
        self.patch(meetbot, "clear_stale_profile_locks", lambda: [])
        self.patch(conductor, "notify", self.sent.append)
        self.patch(conductor, "ask_model", lambda prompt, system=None, schema=None: (self.reviews.append(prompt), dict(self.review))[1])
        self.patch(conductor, "is_solo", lambda d: self.solo)
        self.patch(conductor, "warm_voice", lambda: 0)
        self.patch(conductor, "propose_action", lambda *a, **k: None)
        self.patch(conductor, "stream_omni", fakes.streamer(lambda: self.answer, self.prompts, lambda a: self.pieces(a) if self.pieces else [a]))
        # Passage by passage, as heard.
        self.patch(conductor, "open_speaker", fakes.opener(self.said, self.speakers, joined=False,
                                                           limits=passages.Limits(600, 400, None)))
        self.t0 = time.time() + 3600
        store.update("ev1", lambda r: {"key": "ev1", "title": "Partner sync", "url": "https://meet.google.com/abc-defg-hij",
                                       "code": "abc-defg-hij", "start": self.t0, "end": self.t0 + 1800,
                                       "attend": True, "speak": True, "chat": False, "status": "scheduled"})
        self.c = conductor.Conductor()
        self.c.offer_inline = True
        self.c.tick(self.t0 - 100)
        self.bot.flags.update(in_call=True, realtime_ready=True)
        self.c.tick(self.t0)
        self.sent.clear()

    def patch(self, target, name, value):
        p = patch.object(target, name, value)
        p.start()
        self.addCleanup(p.stop)

    def patch_env(self, env):
        p = patch.dict(os.environ, env)
        p.start()
        self.addCleanup(p.stop)

    def caption(self, at, who, text):
        with open(self.out / "transcript.txt", "a") as f:
            f.write("[%s] %s: %s\n" % (datetime.fromtimestamp(self.t0 + at).strftime("%H:%M:%S"), who, text))

    def ask(self, at, text, who="Alex Morgan"):
        self.caption(at, who, text)
        self.c.tick(self.t0 + at + 6)
        if self.c._worker is not None:
            self.c._worker.join(5)

    def me(self):
        return store.load()["ev1"]

    def test_alone_with_owner_the_answer_is_spoken_while_it_is_still_being_written(self):
        heard_during = []

        def pieces(answer):
            yield "Tomorrow looks light. You have "
            heard_during.append(list(self.said))            # the turn is still writing …
            yield "one call at noon. Then the stand-up"
            heard_during.append(list(self.said))
            yield " until twelve twenty."
        self.pieces = pieces
        self.answer = "Tomorrow looks light. You have one call at noon. Then the stand-up until twelve twenty."
        self.ask(1, "Omni, what is on my calendar tomorrow?")
        self.assertEqual(heard_during[0], ["Tomorrow looks light."], "… and the first sentence is already being spoken")
        self.assertEqual(heard_during[1], ["Tomorrow looks light.", "You have one call at noon."])
        self.assertEqual(self.said, ["Tomorrow looks light.", "You have one call at noon.", "Then the stand-up until twelve twenty."])
        self.assertEqual(self.reviews, [], "alone with him there is no model review to wait for")
        self.assertEqual(self.sent, ['Omni said in Partner sync (you asked: "Omni, what is on my calendar tomorrow?"):\n' + self.answer])
        spoken = self.me()["spoken"][-1]
        self.assertEqual((spoken["text"], spoken["solo"], spoken["via"]), (self.answer, True, "voice"))
        self.assertNotIn("partial", spoken)
        self.assertTrue(self.speakers[0].finished)

    def test_the_sentence_before_a_tool_call_is_spoken_while_the_tool_runs(self):
        heard_during = []

        def pieces(answer):
            yield "Let me check your calendar."
            yield None                                        # a tool starts
            heard_during.append(list(self.said))
            yield "Tomorrow is clear."
        self.pieces = pieces
        self.ask(1, "Omni, what is on tomorrow?")
        self.assertEqual(heard_during, [["Let me check your calendar."]])
        self.assertEqual(self.said, ["Let me check your calendar.", "Tomorrow is clear."])
        self.assertNotIn(self.said[0], assistant.ACKS)

    def test_a_later_passage_that_fails_its_check_stops_the_speech_and_owner_gets_the_rest(self):
        self.answer = ("The staging key is rotated. It is sk-live_abcdefghijklmnopqrstuvwxyz for now. "
                       "Tell me if you want it changed.")
        self.pieces = lambda a: [a[:40], a[40:]]
        self.ask(1, "Omni, what is the staging key?")
        self.assertEqual(self.said[0], "The staging key is rotated.", "what was checked was spoken")
        self.assertIn(self.said[1], assistant.DEFLECTIONS)
        self.assertEqual(len(self.said), 2, "the passage that failed, and everything after it, was never voiced")
        self.assertFalse(any("sk-live" in s or "changed" in s for s in self.said))
        note = self.sent[-1]
        self.assertIn("stopped speaking in Partner sync", note)
        self.assertIn("a credential", note)
        self.assertIn("It said:\nThe staging key is rotated.", note)
        self.assertIn("Not said:\nIt is sk-live", note)
        self.assertTrue(note.endswith("Tell me if you want it changed."), "everything that was not voiced, in order")
        m = self.me()
        self.assertTrue(m["spoken"][-1]["partial"])
        self.assertEqual(m["spoken"][-1]["text"], "The staging key is rotated.")
        self.assertTrue(any(r.get("deflection") for r in m["spoken"]))
        self.assertIn("contains a credential", m["held"][-1]["why"])

    def test_someone_joining_mid_answer_stops_what_was_only_checked_for_owner(self):
        def pieces(answer):
            yield "Dana's address is dana@example.com. "
            self.solo = False                                 # a third person is admitted
            yield "Her number is on the invoice. "
            yield "That is all."
        self.pieces = pieces
        self.answer = "Dana's address is dana@example.com. Her number is on the invoice. That is all."
        self.ask(1, "Omni, how do I reach Dana?")
        self.assertEqual(self.said, ["Dana's address is dana@example.com."])
        self.assertIn("someone else joined the call", self.sent[-1])
        self.assertIn("Not said:\nHer number is on the invoice. That is all.", self.sent[-1])
        self.assertEqual(self.speakers[0].stopped, "someone else joined the call, and the rest had only been checked for you alone")

    def test_with_others_present_nothing_is_voiced_before_the_whole_answer_passed_the_review(self):
        self.solo = False
        heard_during = []

        def pieces(answer):
            yield "Here is the recap. "
            heard_during.append(list(self.said))
            yield "We ship on Friday."
            heard_during.append((list(self.said), list(self.reviews)))
        self.pieces = pieces
        self.answer = "Here is the recap. We ship on Friday."
        self.ask(1, "Omni, recap please.")
        self.assertEqual(heard_during, [[], ([], [])], "not a word while the answer is being written, and no review of half an answer")
        self.assertEqual(len(self.reviews), 1)
        self.assertIn("Here is the recap. We ship on Friday.", self.reviews[0], "the review reads the WHOLE answer")
        self.assertEqual(self.said, ["Here is the recap.", "We ship on Friday."], "then it is spoken, passage by passage")
        self.assertIn("OTHER PEOPLE ARE IN THIS CALL", self.prompts[0])
        self.assertIn("review_ms", self.me()["timings"][-1])

    def test_with_others_present_a_private_answer_is_never_voiced(self):
        self.solo = False
        self.answer, self.review = "You are free Thursday at three with Dana.", {"ok": False, "reason": "schedule details"}
        self.ask(1, "Omni, when am I free?")
        self.assertEqual(len(self.said), 1)
        self.assertIn(self.said[0], assistant.DEFLECTIONS)
        self.assertIn("held back", self.sent[-1])
        self.assertIn("You are free Thursday", self.sent[-1])
        self.answer, self.review = "Her email is dana@example.com.", {"ok": True, "reason": ""}
        before = len(self.reviews)
        self.ask(20, "Omni, what is Dana's email?")
        self.assertIn(self.said[-1], assistant.DEFLECTIONS)
        self.assertEqual(len(self.reviews), before, "contact details never even reach the review")
        self.review = {"nonsense": True}
        self.answer = "We ship on Friday."
        self.ask(40, "Omni, when do we ship?")
        self.assertIn(self.said[-1], assistant.DEFLECTIONS, "an unreadable review refuses")

    def test_the_silence_marker_is_never_spoken_even_when_it_arrives_in_pieces(self):
        self.pieces = lambda a: ["[SIL", "ENT", "]"]
        self.answer = "[SILENT]"
        self.ask(1, "I was telling Omni about it earlier.")
        self.assertEqual(self.said, [])
        self.assertEqual(self.me()["silent"][-1]["reason"], "not a request")
        self.assertEqual(self.sent, [])
        self.pieces = lambda a: ["[S"]
        self.answer = "[S"
        self.ask(10, "Omni, say the first two characters of the marker.")
        self.assertEqual(self.said, ["[S"], "a reply that merely looks like the start of the marker is still spoken")
        self.said.clear()
        self.answer = "**  **"
        self.pieces = None
        n = len(self.sent)
        self.ask(14, "Omni, say nothing at all please.")
        self.assertEqual((self.said, len(self.sent)), ([], n), "nothing speakable: no empty line is reported as said")
        self.pieces = lambda a: ["[", "Laughs] ", "Sure. "]
        self.answer = "[Laughs] Sure. "
        self.ask(20, "Omni, are you there?")
        self.assertEqual(self.said, ["[Laughs] Sure."], "text that only starts like the marker is not swallowed")

    def test_speaking_revoked_mid_answer_stops_it(self):
        def pieces(answer):
            yield "The first part. "
            tools.cancel({"meeting": "ev1", "scope": "speech"})
            yield "The second part. "
        self.pieces = pieces
        self.answer = "The first part. The second part. "
        self.ask(1, "Omni, tell me both parts.")
        self.assertEqual(self.said, ["The first part."])
        self.assertIn("speaking is no longer approved", self.sent[-1])

    def test_owner_saying_stop_silences_omni_and_is_not_a_new_question(self):
        release = threading.Event()

        def pieces(answer):
            yield "A very long answer begins. "
            release.wait(5)
            yield "And it goes on. "
        self.pieces = pieces
        self.answer = "A very long answer begins. And it goes on. "
        self.caption(1, "Alex Morgan", "Omni, tell me everything.")
        self.c.tick(self.t0 + 7)
        deadline = time.time() + 2
        while not self.said and time.time() < deadline:
            time.sleep(0.01)
        self.caption(8, "Dana", "Stop.")
        self.c.tick(self.t0 + 9)
        self.assertIsNone(self.speakers[0].stopped, "only Alex can stop it")
        self.assertTrue(self.speakers[0].speaking)
        self.caption(10, "Alex Morgan", "Omni, stop.")
        self.c.tick(self.t0 + 11)
        self.assertEqual(self.speakers[0].stopped, "you said stop")
        release.set()
        self.c._worker.join(5)
        self.assertEqual(self.said, ["A very long answer begins."])
        self.assertIn("you said stop", self.sent[-1])
        self.assertIsNone(self.c._speaking)
        n = len(self.prompts)
        self.c.tick(self.t0 + 20)
        if self.c._worker is not None:
            self.c._worker.join(5)
        self.assertEqual(len(self.prompts), n, '"Omni, stop." does not start another turn')

    def test_thanks_at_the_end_of_his_request_does_not_stop_an_answer_that_has_not_started(self):
        release = threading.Event()

        def pieces(answer):
            release.wait(5)                                   # the turn is still thinking: nothing heard yet
            yield "Here is the recap. "
        self.pieces = pieces
        self.caption(1, "Alex Morgan", "Omni, can you recap?")
        self.c.tick(self.t0 + 7)
        self.caption(8, "Alex Morgan", "Thanks.")
        self.c.tick(self.t0 + 9)
        self.assertIsNone(self.speakers[0].stopped)
        release.set()
        self.c._worker.join(5)
        self.assertEqual(self.said, ["Here is the recap."])

    def test_an_answer_longer_than_omni_says_at_once_is_cut_at_a_passage_and_the_rest_sent(self):
        sentence = "This sentence is exactly as long as it needs to be for the test. "
        self.answer = sentence * 40
        self.ask(1, "Omni, tell me everything.")
        spoken = " ".join(s for s in self.said if s not in assistant.DEFLECTIONS)
        self.assertLessEqual(len(spoken), assistant.SOLO_MAX_CHARS)
        self.assertGreater(len(spoken), assistant.SOLO_MAX_CHARS - 2 * len(sentence))
        self.assertIn("longer than Omni says in one answer", self.sent[-1])

    def test_a_slow_turn_gets_one_short_line_and_a_failed_one_says_so(self):
        self.answer = lambda prompt, session: (time.sleep(0.3), "Done: three tasks are open.")[1]
        with patch.object(assistant, "ACK_AFTER_S", 0.05):
            self.ask(1, "Omni, how many tasks are open?")
        self.assertIn(self.said[0], assistant.ACKS)
        self.assertEqual(self.said[1:], ["Done: three tasks are open."])
        self.assertTrue(self.sent[-1].endswith("Done: three tasks are open."), "the fixed line is not part of the answer he is sent")
        self.answer = None
        self.ask(20, "Omni, what is new in my vault?")
        self.assertIn(self.said[-1], assistant.TIMEOUT_LINES)
        self.assertIn("could not answer", self.sent[-1])

    def test_no_voice_at_all_is_reported_with_the_answer(self):
        self.patch(conductor, "open_speaker", fakes.opener(self.said, self.speakers, joined=False, error="no voice engine answered"))
        self.ask(1, "Omni, what did we decide?")
        self.assertEqual(self.said, [])
        self.assertIn("did not speak in Partner sync", self.sent[-1])
        self.assertIn("the voice failed: no voice engine answered", self.sent[-1])
        self.assertIn("Not said:\nHere is the recap.", self.sent[-1])
        self.patch(conductor, "open_speaker", lambda d, gate: (_ for _ in ()).throw(speech.SpeechError("BlackHole 2ch is not an audio output")))
        self.ask(20, "Omni, again?")
        self.assertIn("Omni could not speak in Partner sync: BlackHole 2ch is not an audio output", self.sent[-1])

    def test_owner_is_told_once_when_the_meeting_voice_was_not_his_chosen_one(self):
        plan = types.SimpleNamespace(limits=passages.Limits(), steps=[types.SimpleNamespace(label="phonon/hadley")], source="prism")
        self.patch(conductor, "open_speaker", fakes.opener(self.said, self.speakers, joined=False, plan=plan, voices=("the Mac's own voice",)))
        self.ask(1, "Omni, what did we decide?")
        self.ask(20, "Omni, and what is next?")
        notes = [s for s in self.sent if "instead of" in s]
        self.assertEqual(notes, ["Omni spoke with the Mac's own voice instead of phonon/hadley in Partner sync."])
        # Prism's voice hook did not answer at all: he is told that, once.
        self.sent.clear()
        store.update("ev1", lambda r: dict(r, voice_fallback_notified=None))
        plan = types.SimpleNamespace(limits=passages.Limits(), steps=[types.SimpleNamespace(label="Hermes text-to-speech")], source="fallback")
        self.patch(conductor, "open_speaker", fakes.opener(self.said, self.speakers, joined=False, plan=plan, voices=("Hermes text-to-speech",)))
        self.ask(40, "Omni, and after that?")
        self.ask(60, "Omni, and then?")
        notes = [s for s in self.sent if "could not be read from Prism" in s]
        self.assertEqual(len(notes), 1, self.sent)
        self.assertIn("Omni spoke with Hermes text-to-speech, because the Omni voice setting could not be read from Prism, in Partner sync", notes[0])

    def test_every_exchange_leaves_a_timing_line_with_no_content(self):
        self.answer = "Thursday is open and the secret project is called Bluebird."
        self.ask(1, "Omni, what is the secret project called?")
        row = self.me()["timings"][-1]
        for key in ("at", "via", "solo", "caption_to_start_s", "first_text_ms", "first_passage_ms", "turn_ms", "total_ms",
                    "speech_s", "passages", "chars", "voices", "fallbacks", "outcome", "first_synth_ms"):
            self.assertIn(key, row)
        self.assertEqual((row["outcome"], row["via"], row["solo"], row["passages"]), ("said", "voice", True, 1))
        line = (self.out / conductor.TIMING_FILE).read_text()
        self.assertEqual(json.loads(line.splitlines()[-1]), row)
        for private in ("Bluebird", "secret", "Thursday", "Omni,"):
            self.assertNotIn(private, line, "a timing line never holds what was asked or said")
        self.assertEqual(json.loads(tools.status({}))["meetings"][0]["last_timing"], row)
        self.answer = "[SILENT]"
        self.ask(20, "I told Omni already.")
        self.assertEqual(self.me()["timings"][-1]["outcome"], "silent")

    def test_the_spoken_turn_knows_the_chat_and_that_chat_replies_are_off(self):
        Path(self.out, chat.MESSAGES_FILE).write_text(json.dumps({"ts": self.t0, "sender": "Alex Morgan", "text": "@omni the link is in the doc", "id": "m1"}) + "\n")
        self.ask(1, "Omni, did you see my chat message?")
        self.assertIn("@omni the link is in the doc", self.prompts[0])
        self.assertIn("Chat replies are NOT approved", self.prompts[0])
        self.assertIn("omni_meet_allow_chat meeting=ev1", self.prompts[0])

    def test_switching_streaming_off_answers_in_one_piece_as_before(self):
        whole = []
        self.patch(conductor, "ask_omni", lambda prompt, session: (self.prompts.append(prompt), self.answer)[1])
        self.patch(conductor, "say", lambda d, t: whole.append(t) or 1.0)
        self.patch_env({"OMNI_MEET_STREAM": "off"})
        self.ask(1, "Omni, what did we decide?")
        self.assertEqual((whole, self.said, self.speakers), (["Here is the recap."], [], []))

    def test_the_loop_runs_faster_while_omni_is_in_a_call(self):
        self.assertTrue(self.c._live)
        self.assertLess(conductor.FAST_TICK_SECONDS, conductor.TICK_SECONDS)
        tools.cancel({"meeting": "ev1", "scope": "attendance"})
        self.c.tick(self.t0 + 30)
        self.c.tick(self.t0 + 33)
        self.assertFalse(self.c._live)


# ── natural chunking (2026-12-08: "the speech is so cut up that the cadence of a sentence is broken") ──

PHONON = passages.Limits(max_chars=450, pack_chars=240, clause_chars=None)
#: Replies shaped like the ones Omni gave in meetings: times, numbers, abbreviations, quotes, a list.
REPLIES = (
    "Doing well, Alex. I can hear you loud and clear. How are you doing?",
    "This call is on the calendar until two fifty. There’s also an invitation called “Remarks for Episode Two” "
    "that runs until five forty-five, but you haven’t responded to it. Nothing else is on your calendar for today.",
    "Tomorrow, Tuesday, looks light on your primary calendar, aside from one long invitation you have not responded to "
    "yet, and after that the calendar is clear until eleven thirty when you have a scope call with Eleanor followed "
    "right at noon by the stand-up until twelve twenty, which runs long most weeks because everyone joins late and the "
    "agenda keeps growing beyond what anyone planned for. That is it.",
    "Dr. J. Smith said at 3:30 p.m. that revenue grew from 1,250 to 2,400 units, e.g. in March. Version 2.5 ships "
    "Friday, Dec. 12. See www.example.com/plan,v2 for \"the long, slow, steady plan\" (the one we agreed, mostly).",
    "Three things are open:\n1. Send Robin the Buoy spec.\n2. Review the grant draft, which is due Friday.\n"
    "3. Book the venue.\n\nWant me to start on any of them?",
)


class NaturalChunks(unittest.TestCase):
    def cut(self, text, limits=PHONON):
        p = passages.Packer(limits)
        got = p.feed(text) + p.flush()
        return [x.text for x in got], p.pieces

    def streamed(self, text, limits=PHONON, step=1):
        p = passages.Packer(limits)
        got = []
        for i in range(0, len(text), step):
            got += p.feed(text[i:i + step])
        return [x.text for x in got + p.flush()]

    def test_the_cuts_join_back_into_exactly_the_original_text(self):
        for text in REPLIES:
            pieces = passages.chunk_text(text, PHONON)
            self.assertEqual("".join(pieces), text)
            for lim in (passages.Limits(300, 120, 60), passages.Limits(40, 40), passages.Limits(160, 160)):
                self.assertEqual("".join(passages.chunk_text(text, lim)), text, lim)

    def test_streaming_token_by_token_cuts_exactly_where_the_whole_text_is_cut(self):
        for text in REPLIES:
            whole = self.cut(text)[0]
            for step in (1, 3, 7):
                self.assertEqual(self.streamed(text, step=step), whole, (step, text[:30]))

    def test_the_first_chunk_is_a_whole_short_sentence_or_a_whole_clause(self):
        self.assertEqual(self.cut(REPLIES[0])[0][0], "Doing well, Alex.")
        self.assertEqual(self.cut(REPLIES[1])[0][0], "This call is on the calendar until two fifty.")
        first = self.cut(REPLIES[2])[0][0]
        self.assertEqual(first, "Tomorrow, Tuesday, looks light on your primary calendar,", "a clause, not an 80-character slice")
        for text in REPLIES:
            head = self.cut(text)[0][0]
            self.assertRegex(head, r"[.,;:!?”’\"]$|\n", "never ends mid-phrase: %r" % head)

    def test_never_inside_a_number_time_abbreviation_link_quote_or_parenthesis(self):
        chunks, _ = self.cut(REPLIES[3], passages.Limits(300, 40, 30))
        joined = " | ".join(chunks)
        for whole in ("Dr. J. Smith", "3:30 p.m.", "1,250", "2,400", "e.g. in March", "2.5", "Dec. 12",
                      "www.example.com/plan,v2", "\"the long, slow, steady plan\"", "(the one we agreed, mostly)"):
            self.assertTrue(any(whole in c for c in chunks), "%r was split: %s" % (whole, joined))

    def test_later_sentences_stay_whole_and_a_long_one_breaks_at_its_clauses(self):
        chunks, _ = self.cut(REPLIES[2])
        self.assertTrue(all(len(c) <= PHONON.pack_chars for c in chunks), chunks)
        self.assertEqual(chunks[-1], "That is it.")
        self.assertTrue(all(c.endswith((",", ".")) for c in chunks), chunks)
        # A numbered list: one item per sentence, numbering kept with its item.
        chunks, _ = self.cut(REPLIES[4])
        self.assertIn("1. Send Robin the Buoy spec.", chunks)
        self.assertIn("2. Review the grant draft, which is due Friday.", chunks)

    def test_a_long_sentence_without_punctuation_breaks_before_a_conjunction_not_mid_phrase(self):
        text = ("The scope call moved to Thursday afternoon because Eleanor is traveling on Wednesday and the stand-up "
                "stays where it is so nothing else on your calendar changes this week at all as far as I can see. ")
        chunks, _ = self.cut(text, passages.Limits(300, 90, None))
        self.assertGreater(len(chunks), 1)
        self.assertTrue(chunks[1].split()[0] in ("because", "and", "so"), chunks)
        self.assertEqual(" ".join(chunks), " ".join(text.split()))

    def test_the_speaker_groups_ready_sentences_while_audio_is_still_playing(self):
        sink, tts = FakeSink(), StreamingTTS()
        sp = speech.Speaker(Path(tempfile.mkdtemp()), voice.plan(lambda: (200, SETTING)), None, player=sink, synth=tts)
        sp.start()
        sp.say("Doing well, Alex.")
        deadline = time.time() + 2
        while not tts.calls and time.time() < deadline:
            time.sleep(0.005)
        sink.backlog = 1.2                       # the first sentence is playing: more than MIN_LEAD_S left
        sp.say("I can hear you loud and clear.")
        time.sleep(0.15)
        self.assertEqual(len(tts.calls), 1, "it waits for more of the answer instead of synthesizing one sentence")
        sp.say("How are you doing?")
        sink.backlog = 0.0                        # time is running out: take what is ready, together
        sp.finish()
        self.assertEqual([t for _, t in tts.calls], ["Doing well, Alex.", "I can hear you loud and clear. How are you doing?"])
        self.assertLess(speech.Speaker.MIN_LEAD_S, speech.Speaker.LOOKAHEAD_S)


def loud(seconds: float, level: int = 4000) -> bytes:
    return int(level).to_bytes(2, "little", signed=True) * int(speech.SAMPLE_RATE * seconds)


def quiet(seconds: float) -> bytes:
    return b"\x00\x00" * int(speech.SAMPLE_RATE * seconds)


class Joins(unittest.TestCase):
    def test_the_engines_edge_silence_is_trimmed_to_a_margin_and_inner_pauses_are_kept(self):
        t = speech.Trimmer(keep_lead_s=0.03, keep_trail_s=0.06)
        out = t.feed(quiet(0.4)) + t.feed(quiet(0.1) + loud(0.5)) + t.feed(quiet(0.3)) + t.feed(loud(0.2) + quiet(0.5))
        out += t.end()
        secs = len(out) / speech.BYTES_PER_SECOND
        self.assertAlmostEqual(secs, 0.03 + 0.5 + 0.3 + 0.2 + 0.06, places=2)
        t = speech.Trimmer()
        self.assertEqual(t.feed(quiet(0.2)) + t.end(), quiet(0.2), "a passage that is silence throughout is left alone")

    def test_one_natural_pause_between_passages_while_audio_is_queued(self):
        self.assertEqual(speech._pause_after("It ends here."), speech.PAUSE_SENTENCE_S)
        self.assertEqual(speech._pause_after("“quoted.”"), speech.PAUSE_SENTENCE_S)
        self.assertEqual(speech._pause_after("a clause,"), speech.PAUSE_CLAUSE_S)
        self.assertLess(speech.PAUSE_SENTENCE_S, 0.25, "a breath, not a gap")

        class Engine:
            def __init__(self):
                self.calls = []

            def __call__(self, step, text):
                self.calls.append(text)
                return iter([quiet(0.3) + loud(0.4) + quiet(0.3)])
        sink, eng = FakeSink(), Engine()
        sink.backlog = 0.5                       # the previous passage is still being heard
        sp = speech.Speaker(Path(tempfile.mkdtemp()), voice.plan(lambda: (200, SETTING)), None, player=sink, synth=eng)
        sp.start()
        sp.say("One.", joins=False)
        sp.say("Two.", joins=False)
        sp.finish()
        audio = b"".join(sink.audio)
        expected = (speech.KEEP_LEAD_FIRST_S + 0.4 + speech.KEEP_TRAIL_S) + speech.PAUSE_SENTENCE_S + \
                   (speech.KEEP_LEAD_S + 0.4 + speech.KEEP_TRAIL_S)
        self.assertAlmostEqual(len(audio) / speech.BYTES_PER_SECOND, expected, places=2)
        with patch.dict(os.environ, {"OMNI_MEET_TRIM": "off"}):
            sink2 = FakeSink()
            sp = speech.Speaker(Path(tempfile.mkdtemp()), voice.plan(lambda: (200, SETTING)), None, player=sink2, synth=Engine())
            sp.start()
            sp.say("One.", joins=False)
            sp.finish()
            self.assertAlmostEqual(len(b"".join(sink2.audio)) / speech.BYTES_PER_SECOND, 1.0, places=2, msg="off: as the engine made it")


class FixedLines(unittest.TestCase):
    def setUp(self):
        speech._FIXED_AUDIO.clear()
        self.addCleanup(speech._FIXED_AUDIO.clear)

    def test_an_acknowledgement_is_made_once_per_voice_and_then_played_from_memory(self):
        tts = StreamingTTS()
        plan = voice.plan(lambda: (200, SETTING))
        self.assertEqual(speech.warm(plan, assistant.ACKS, synth=tts), len(assistant.ACKS))
        self.assertEqual(speech.warm(plan, assistant.ACKS, synth=tts), 0, "already made")
        n = len(tts.calls)
        sink = FakeSink()
        sp = speech.Speaker(Path(tempfile.mkdtemp()), plan, None, player=sink, synth=tts)
        sp.start()
        sp.say(assistant.ACKS[0], joins=False)
        sp.say("Your next call is at noon.")
        res = sp.finish()
        self.assertEqual([t for _, t in tts.calls[n:]], ["Your next call is at noon."], "the fixed line needed no synthesis")
        self.assertEqual(res.passages, [assistant.ACKS[0], "Your next call is at noon."])
        self.assertEqual(res.first_synth_ms, 0)
        # Answer text is never cached, and nothing is made for the Mac's own voice.
        self.assertIsNone(speech.fixed_audio("phonon/hadley", "Your next call is at noon."))
        apple = voice.plan(lambda: (0, None))
        self.assertEqual(speech.warm(apple, assistant.ACKS, synth=tts), 0)

    def test_the_conductor_registers_every_fixed_line(self):
        for line in assistant.ACKS + assistant.DEFLECTIONS + assistant.TIMEOUT_LINES:
            self.assertIn(line, speech.FIXED_LINES)


# ── the first words, sooner (2026-12-08: about 11 s before even "working on it") ──

class EarlyAck(unittest.TestCase):
    # StreamedMeeting's call and fakes, without inheriting its tests (they run with the early line off).
    patch, patch_env, caption, ask, me = (StreamedMeeting.patch, StreamedMeeting.patch_env, StreamedMeeting.caption,
                                          StreamedMeeting.ask, StreamedMeeting.me)

    def setUp(self):
        StreamedMeeting.setUp(self)
        self.patch_env({"OMNI_MEET_EARLY_ACK": "on"})

    def test_a_lookup_gets_its_fixed_line_at_once_and_the_turn_is_told(self):
        heard_at_start = []

        def pieces(answer):
            heard_at_start.append(list(self.said))          # the turn has only just started …
            yield "Your next call is at noon."
        self.pieces = pieces
        self.answer = "Your next call is at noon."
        self.ask(1, "Hey Omni, what do we have on our calendar for the rest of today?")
        self.assertEqual(len(heard_at_start[0]), 1)
        self.assertIn(heard_at_start[0][0], assistant.ACKS, "… and the acknowledgement is already being heard")
        self.assertEqual(self.said[1:], ["Your next call is at noon."])
        self.assertIn('You have ALREADY said "%s"' % self.said[0], self.prompts[0])
        row = self.me()["timings"][-1]
        self.assertEqual(row["ack"], "predicted")
        self.assertLess(row["ack_ms"], 1000)
        self.assertEqual(self.me()["spoken"][-1]["text"], "Your next call is at noon.", "the fixed line is not the answer")
        self.assertTrue(self.sent[-1].endswith("Your next call is at noon."))

    def test_a_conversational_line_gets_no_acknowledgement(self):
        self.ask(1, "Hey Omni, how are you doing today?")
        self.assertEqual(self.said, ["Here is the recap."])
        self.assertNotIn("ALREADY said", self.prompts[0])
        self.assertNotIn("ack", self.me()["timings"][-1])

    def test_the_moment_a_tool_starts_with_nothing_said_the_fixed_line_plays(self):
        heard = []

        def pieces(answer):
            yield None                                      # the turn starts a tool before writing anything
            heard.append(list(self.said))
            yield "Minutes is recording."
        self.pieces = pieces
        self.answer = "Minutes is recording."
        self.ask(1, "Okay, Omni. Are you using the minutes app as well?")
        self.assertEqual(len(heard[0]), 1)
        self.assertIn(heard[0][0], assistant.ACKS)
        row = self.me()["timings"][-1]
        self.assertEqual(row["ack"], "tool")
        self.assertIn("first_tool_ms", row)

    def test_only_one_fixed_line_and_never_after_the_answer_started(self):
        def pieces(answer):
            yield "Let me look. "
            yield None
            yield "Noon."
        self.pieces = pieces
        self.answer = "Let me look. Noon."
        self.ask(1, "Omni, how are you?")
        self.assertEqual(self.said, ["Let me look.", "Noon."])
        self.assertTrue(assistant.ACK_AFTER_S <= 3.5)

    def test_switched_off_it_waits_for_a_slow_turn_as_before(self):
        self.patch_env({"OMNI_MEET_EARLY_ACK": "off"})
        self.ask(1, "Omni, what is on my calendar?")
        self.assertEqual(self.said, ["Here is the recap."])

    def test_the_turn_knows_the_time_the_meeting_and_the_recording_without_a_tool(self):
        store.update("ev1", lambda r: dict(r, recording=True))
        self.ask(1, "Omni, are you using Minutes to transcribe this?")
        p = self.prompts[0]
        self.assertIn("What you already know (no tool call needed)", p)
        self.assertIn("- Now: ", p)
        self.assertIn("Minutes is recording this call.", p)
        self.assertIn("This meeting is scheduled", p)
        self.assertIn("scripts/omni_cli.py calendar today --json", p)
        self.assertIn(str(conductor.REPO), p)
        self.assertTrue(assistant.predicts_tools("what's on my calendar tomorrow"))
        for line in ("how are you doing today?", "thank you, Omni", "I just wanted to make sure you are here"):
            self.assertFalse(assistant.predicts_tools(line), line)


if __name__ == "__main__":
    unittest.main()
