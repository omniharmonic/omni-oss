---
name: omni-commitments
description: The owner's commitments ledger — what he promised in meetings, what others promised him, and proposals awaiting his yes/no. Use for "what did I commit to", "what are people waiting on from me", or when he says drop/keep/done about a captured commitment.
version: 1.0.0
metadata:
  hermes:
    tags: [omni, commitments, promises, parachute]
    category: productivity
---

# Omni commitments ledger

Meeting transcripts are mined for commitments by `scripts/ledger.py`
(via `omni_cli.py extract`). Each becomes a `promise` note (the evidence)
and, if clear, a task:

- The owner's clear commitment  -> task on his list  (promise `tracked`)
- Someone's commitment to him  -> `waiting` task     (promise `tracked`)
- Between other people         -> `fyi`, never surfaced
- Ambiguous                    -> `proposed`, shown at most twice, then `stale`

Commands (`venv/bin/python scripts/omni_cli.py …` in the Omni repo):

| Need | Command |
|---|---|
| What's open / needs a decision | `open-loops` |
| He says "yes, that's mine" | `loop <promise-id> keep` |
| He says "not mine" / "drop it" | `loop <promise-id> drop` |
| He says it's done | `loop <promise-id> done` |

Never create or edit `promise` notes directly, and never tag a promise
`task` — routing lives in ledger.py so it happens exactly once.

## Reconcile promise and task records

Before surfacing or changing a commitment, group records with the same owner,
deliverable, and deadline. Treat an obvious transcription variant in an audience
or label as the same obligation only when explicit record linkage and the matching
owner, deliverable, and deadline corroborate it; the linkage prevents a plausible
wording correction from collapsing distinct work. Do not merge commitments merely
because their labels or subject matter are similar: different deadlines or
materially different output language may represent a revision, a later stage, or
a separate obligation. Unless supplied evidence establishes supersession or
continuation, reconcile them separately while noting the possible relationship. When a tracked promise has a
supplied ledger-created task, make the task the single actionable record and treat
the promise as cited evidence; never create a second task for the same obligation. A passed deadline
or calendar checkpoint does not prove completion, so verify the artifact, thread,
or current task state before marking it done. Keep completion, deferral, and drop
as distinct choices against the existing task.

Classify overdue commitments by whether useful action survives the deadline.
Ignore one-time attendance and meeting-specific preparation after the event unless
the evidence contains a current follow-up or unfinished deliverable. For stale
outputs that could still matter, surface reconciliation rather than assuming they
remain urgent: recommend verifying completion first, then offer resume and drop as
distinct choices. For stale commitments involving a payment, transfer, or other
financial action, reconcile against current records before offering execution;
an old transcript establishes the promise, not the transaction's present status
or authorization. Do not claim the recipient is still waiting without current
evidence.
