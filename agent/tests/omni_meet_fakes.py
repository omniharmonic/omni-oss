"""Stand-ins for Omni's meeting voice in the conductor tests: a streamed turn and a speaker, no audio.

``FakeSpeaker`` keeps the real one's contract (hermes/plugins/omni-meet/speech.py ``Speaker``): each
passage passes the gate immediately before it is "voiced"; a gate that says no stops everything after
it; ``finish`` reports what was voiced and what was not.
"""

from __future__ import annotations

import types


class FakeSpeaker:
    def __init__(self, said, gate=None, limits=None, error=None, voices=("studio/voice",), plan=None):
        self.said, self.gate, self.error = said, gate, error
        self.plan = plan or types.SimpleNamespace(limits=limits, steps=[types.SimpleNamespace(label=voices[0])], source="prism")
        self.voices = list(voices)
        self.passages, self.unspoken, self.stopped = [], [], None
        self.finished = False

    def say(self, text, joins=True):
        text = " ".join((text or "").split())
        if not text:
            return
        if self.stopped or self.error:
            self.unspoken.append(text)
            return
        why = self.gate(text) if self.gate else None
        if why:
            self.unspoken.append(text)
            self.stopped = why
            return
        self.passages.append(text)
        self.said.append(text)

    def stop(self, reason):
        self.stopped = self.stopped or reason

    def spoke_anything(self):
        return bool(self.passages)

    @property
    def speaking(self):
        return bool(self.passages)

    def finish(self, timeout=None):
        self.finished = True
        return types.SimpleNamespace(
            passages=list(self.passages), unspoken=list(self.unspoken), seconds=float(len(self.passages)),
            stopped=self.stopped, error=self.error, voices=self.voices if self.passages else [], fallbacks=[],
            cut=False, first_audio_at=None, first_synth_ms=5 if self.passages else None, text=" ".join(self.passages))


def whole_passages(said):
    """``said`` as the tests written before streaming see it: one entry per answer. A speaker made by
    ``opener(said)`` appends each answer's passages joined, when it finishes."""
    return said


def opener(said, speakers=None, joined=True, **kw):
    """A ``conductor.open_speaker`` replacement. With ``joined`` an answer's passages are recorded as one
    string when it finishes (what a listener heard as one answer); otherwise passage by passage."""
    def open_speaker(meeting_dir, gate):
        heard = [] if joined else said
        sp = FakeSpeaker(heard, gate, **kw)
        if joined:
            done = sp.finish

            def finish(timeout=None):
                res = done(timeout)
                # Fixed lines (an acknowledgement, a deflection) are their own entries, as they are heard.
                said.extend(_as_heard(sp))
                return res
            sp.finish = finish
            sp.solo_lines = []
            say = sp.say

            def say_line(text, joins=True):
                before = len(sp.passages)
                say(text, joins)
                if not joins and len(sp.passages) > before:
                    sp.solo_lines.append(len(sp.passages) - 1)
            sp.say = say_line
        if speakers is not None:
            speakers.append(sp)
        return sp
    return open_speaker


def _as_heard(sp):
    out, run = [], []
    for i, p in enumerate(sp.passages):
        if i in sp.solo_lines:
            if run:
                out.append(" ".join(run))
                run = []
            out.append(p)
        else:
            run.append(p)
    if run:
        out.append(" ".join(run))
    return out


def streamer(get_answer, prompts, pieces=None):
    """A ``conductor.stream_omni`` replacement: the turn's answer arrives in one piece (or in ``pieces``)."""
    def stream_omni(prompt, session, on_text, on_pause=None):
        prompts.append(prompt)
        answer = get_answer()
        if callable(answer):
            answer = answer(prompt, session)
        if answer is None:
            return None
        for piece in (pieces(answer) if pieces else [answer]):
            if piece is None:
                if on_pause:
                    on_pause()
            else:
                on_text(piece)
        return answer
    return stream_omni
