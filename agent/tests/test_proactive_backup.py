"""A model that stops answering costs nothing: the backup decides, no item is lost, he hears within minutes."""
import json
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from proactive_intelligence.backup import BackupReasoner, ModelsUnavailable  # noqa: E402
from proactive_intelligence.runner import Runner  # noqa: E402
from proactive_intelligence.state import State, WAITED_MS  # noqa: E402

NOW = int(datetime(2026, 12, 28, 14, 0, tzinfo=ZoneInfo("America/Edmonton")).timestamp() * 1000)
HOUR = 3600000


def event(id='1', at=NOW, **kw):
    return dict(dict(id=id, revision='r1', kind='reply-owed', entity='e' + id, occurred_at=at, content='Dana asks', url='note:' + id), **kw)


def reply(*ids):
    return json.dumps({'decisions': [{'sourceId': i, 'sourceRevision': 'r1', 'action': 'ignore', 'title': 't', 'summary': 's', 'body': 'b', 'evidence': [{'sourceId': i, 'revision': 'r1'}]} for i in ids]})


class Down:
    def __init__(self, error=None): self.error = error or RuntimeError('ModelCallError at a.py:1: model_not_found')
    def reason(self, packet): raise self.error


def answers(*texts):
    queue = list(texts)
    def complete(prompt, job, system):
        answer = queue.pop(0)
        if isinstance(answer, Exception): raise answer
        return answer
    return complete


def backup(*texts, error=None):
    return BackupReasoner(Down(error), answers(*texts), {'model': 'local/x', 'provider': 'lmstudio'})


class Fallback(unittest.TestCase):
    packet = {'events': [event('1'), event('2')]}

    def test_the_backup_answers_and_says_so(self):
        usage = backup(reply('1', '2')).reason(self.packet)['usage']
        self.assertEqual(usage, {'model': 'local/x', 'provider': 'lmstudio', 'backup': True, 'primaryFailure': 'model_not_found'})

    def test_an_unreadable_or_partial_answer_gets_one_more_try(self):
        self.assertEqual(len(backup('sorry', reply('2', '1')).reason(self.packet)['decisions']), 2)
        with self.assertRaises(ValueError): backup(reply('1'), reply('1', '1')).reason(self.packet)

    def test_no_model_at_all_is_an_outage_but_two_timeouts_are_not(self):
        with self.assertRaises(ModelsUnavailable): backup(RuntimeError('unreachable: ConnectionRefusedError')).reason(self.packet)
        with self.assertRaises(TimeoutError): backup(RuntimeError('unreachable: TimeoutError'), error=TimeoutError()).reason(self.packet)

    def test_a_packet_too_large_is_not_sent_on(self):
        with self.assertRaisesRegex(ValueError, 'bounded'): backup(error=ValueError('bounded input packet plus system exceeded')).reason(self.packet)

    def test_a_working_first_model_is_left_alone(self):
        class Fine:
            def reason(self, packet): return 'answer'
        self.assertEqual(BackupReasoner(Fine(), answers()).reason({}), 'answer')


class NothingLost(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.path = Path(self.temp.name) / 's.db'; self.state = State(self.path)
    def tearDown(self): self.state.db.close(); self.temp.cleanup()
    def add(self, *events): self.state.ingest('mail', '1', list(events), now=NOW, coalesce_ms=0)
    def item(self): return tuple(self.state.db.execute('SELECT status,attempts FROM queue').fetchone())

    def test_an_outage_costs_neither_tries_nor_budget_and_the_item_is_checked_after(self):
        self.add(event())
        for _ in range(6):
            with self.assertRaises(ModelsUnavailable):
                Runner(self.state, backup(RuntimeError('down')), clock=lambda: NOW).tick()
        self.assertEqual(self.item(), ('queued', 0))
        self.assertEqual({r[0] for r in self.state.db.execute('SELECT bucket FROM runs')}, {'outage'})
        self.assertTrue(Runner(self.state, backup(reply('1')), clock=lambda: NOW).tick()['wakeAgent'])
        self.assertEqual(self.item(), ('done', 1))
        self.assertTrue(any(json.loads(r[0] or 'null') and json.loads(r[0]).get('backup') for r in self.state.db.execute('SELECT usage FROM runs')))

    def test_an_item_no_model_can_answer_still_stops_after_three(self):
        self.add(event())
        for n in range(3):
            with self.assertRaises(ValueError):
                Runner(self.state, backup('no', 'no'), clock=lambda n=n: NOW + n * HOUR).tick()
        self.assertEqual(self.item(), ('failed', 3))

    def test_what_waited_longest_is_not_starved_by_newer_items(self):
        self.add(*[event('new%d' % i, at=NOW + i, content='x' * 700) for i in range(12)])
        self.state.ingest('mail', '1', [event('old', at=NOW - 5 * 24 * HOUR)], now=NOW - 2 * WAITED_MS, coalesce_ms=0)
        self.assertIn('old', [e['id'] for e in self.state.preflight_events(NOW)])
        picked = [e['id'] for e in self.state.reserve(NOW)[1]]
        self.assertEqual(picked[:2], ['new11', 'old'])


if __name__ == '__main__': unittest.main()
