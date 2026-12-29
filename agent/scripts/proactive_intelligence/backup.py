"""A second model for the proactive engine: when the first cannot answer, the job `proactive.backup` in
config/models.yaml does. No tools, no memory, no Hermes: it decides from the packet alone.

On 2026-12-28 the only configured model was retired by its provider; nine runs failed before anyone knew, and
items were dropped for good after three tries. An outage must never count against an item (ModelsUnavailable)."""
import json
import logging
import re

from .hermes_adapter import cards_system, extract_json_object

logger = logging.getLogger(__name__)
JOB = 'proactive.backup'
TRIES = 2   # a local model now and then answers without readable JSON; one more try settles most of those
NO_TOOLS = '\n\nThis run has no tools, memory or skills. Decide from the supplied packet alone.'


class ModelsUnavailable(RuntimeError):
    """No model could be asked. Says nothing about the items, so they keep their tries and the run costs no budget."""


def failure_name(error):
    """A short name for why the first model failed, never source content."""
    if isinstance(error, TimeoutError): return 'timeout'
    text = str(error)
    if text.startswith('ModelCallError'): return re.sub(r'[^a-z0-9_ -]', '', text.rsplit(':', 1)[-1].lower()).strip()[:60] or 'model-call'
    return re.split(r'[^A-Za-z]', text, maxsplit=1)[0][:40] or type(error).__name__


def covers(result, packet):
    """One decision per event, no more and no fewer."""
    decisions = result.get('decisions')
    if not isinstance(decisions, list) or not all(isinstance(d, dict) for d in decisions): return False
    return sorted(str(d.get('sourceId')) for d in decisions) == sorted(str(e['id']) for e in packet['events'])


class BackupReasoner:
    def __init__(self, primary, complete=None, route=None):
        self.primary, self.complete, self.route = primary, complete, route

    def _load(self):
        if self.complete is None:
            import omni_llm
            self.complete = omni_llm.complete
            self.route = (omni_llm.routes_for(JOB) or [{}])[0]
        return self.route or {}

    def reason(self, packet):
        try:
            return self.primary.reason(packet)
        except Exception as error:
            # Too large for any model: the packet's fault, not the model's.
            if isinstance(error, ValueError) and str(error).startswith('bounded input packet'): raise
            return self._backup(packet, error)

    def _backup(self, packet, first):
        from .runner import SYSTEM
        why = failure_name(first)
        logger.warning('proactive: first model failed (%s); asking the backup', why)
        system = (cards_system() if packet.get('mode') == 'cards' else SYSTEM) + NO_TOOLS
        problem = None
        for _ in range(TRIES):
            try:
                route = self._load()
                text = self.complete(json.dumps(packet), job=JOB, system=system)
            except Exception as error:
                # Both timed out: this packet may be what hangs them, so it counts as a try and cannot block the queue.
                if why == 'timeout' and 'TimeoutError' in str(error): raise TimeoutError('both models timed out') from first
                raise ModelsUnavailable('first model: %s; backup: %s' % (why, type(error).__name__)) from first
            try:
                result = extract_json_object(text)
                if not covers(result, packet): raise ValueError('backup reply does not cover every item once')
                result['usage'] = {'model': route.get('model'), 'provider': route.get('provider'), 'backup': True, 'primaryFailure': why}
                return result
            except ValueError as error:
                problem = error
        raise problem
