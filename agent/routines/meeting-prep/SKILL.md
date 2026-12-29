---
name: meeting-prep
description: "Meeting prep — Omni scheduled routine. You are preparing {{owner.call_me}}'s pre-meeting briefs for the next 24 hours."
version: 1.0.0
metadata:
  omni:
    schedule: "30 4 * * 1-5"
    timezone: "{{owner.timezone}}"
    runtime: desktop
    routine_id: none
    writes: "vault/agent/meeting-prep/{date}-{title}"
    tag: meeting-prep
  hermes:
    tags: [omni, routine]
    category: omni-routines
---

You are preparing {{owner.call_me}}'s pre-meeting briefs for the next 24 hours.

1. Read {{owner.call_me}}'s Google Calendar for today and tomorrow (the account
   {{owner.email}}). For each event that has at least one external
   attendee (skip solo focus blocks, holds, and all-day events):
2. Research the meeting using the Parachute vault: who the attendees are
   (person notes), the relevant project, recent related emails/messages/
   transcripts, open tasks, and the last interaction. Keep {{owner.call_me}}'s privacy
   rules — this brief is for them only.
3. Write ONE concise prep brief (plain text, ~120-200 words: who, why now,
   what's at stake, recommended objective, 2-3 talking points, any open
   thread to close). No markdown headers.
4. Save it to Parachute with the create-note tool EXACTLY as:
     path:    vault/agent/meeting-prep/{YYYY-MM-DD}-{kebab-title}
              ({YYYY-MM-DD} = the meeting's local date; {kebab-title} =
               the event title lowercased, non-alphanumerics → hyphens)
     tags:    ["meeting-prep"]
     metadata: {
       "type": "meeting-prep",
       "event_date": "{YYYY-MM-DD}",          // meeting's local date
       "event_title": "{exact calendar title}",
       "event_start": "{ISO-8601 with the local UTC offset}",
       "event_id": "{Google Calendar event id, if available}",
       "attendees": ["{name or email}", "…"]   // a LIST, one attendee per item; leave the key out if unknown
     }
     content: the prep brief text (this is shown to {{owner.call_me}} verbatim).

If a brief for that event_id/date+title already exists, update it instead of creating a duplicate.
Only create notes for real external meetings. Do not create a note if you can't find enough to say something useful.

<!-- field-shapes:begin contract=v1 sha256=6e6b3b6efacd · GENERATED from vault-shapes.json — do not edit by hand -->
## Field shapes (bind hard — every note you create or update)

The vault validates these shapes; a wrong one is a warning on that note forever and breaks Prism's database views. This block is generated from the approved schema (Prism `packages/core/src/lib/schemas/vault-shapes.json`); the write guards and the daily vault lint enforce the same rules.

- LIST fields are lists, and an empty list is ABSENT: never write `""` (or `" "`, or `[""]`) to a list field. Nothing to say → leave the key out; to clear a list, write `[]`. One value is still a list: `["[[…]]"]`. The list fields — person: `organizations`, `projects`, `aliases`, `emails`; organization: `people`, `projects`, `aliases`; project: `collaborators`, `aliases`, `keywords`; concept: `aliases`, `related`, `sectors`, `scales`; briefing: `projects`, `people`; meeting: `projects`, `attendees`, `concepts`, `organizations`; transcript: `projects`, `attendees`; research: `projects`; decision-record: `participants`; grant-application: `collaborators`; message-thread: `participants`, `participantIds`.
- No empty scalars either: omit a field you have no value for (`source`, `role`, `contact`, `confidence`, `due`, …) instead of writing `""`.
- Project links point at the project NOTE, never the folder: `[[vault/projects/<slug>/PROJECT]]`. `[[vault/projects/<slug>]]` resolves to nothing. Only link a project slug that already has that note (query-notes { id: "vault/projects/<slug>/PROJECT" }); otherwise mention it in prose.
- People links point at an EXISTING person note path you looked up; never invent `[[vault/people/<Title Name>]]`.
- Keep what you write linked: a meeting, transcript, briefing or research note names its people and projects in the list fields above (`attendees` / `people` / `projects`) as links to those existing notes — that is what keeps the vault connected.
- `confidence` on person / project / organization / concept is a label: `high`, `medium` or `low` (never a number).
- Task `status` (only when you touch an existing task): `pending`, `in-progress`, `blocked`, `waiting`, `completed`, `cancelled`, `archived` (`todo`/`done` only on ClickUp mirrors). Status lives in metadata, never as a tag.
- meeting / transcript `source`: one lower-case word — `fathom`, `meetily`, `fireflies`, `voice`, `calendar` or `manual`; leave an existing `source` exactly as it is.
- `recording_id` is text (`"12345"`, quoted), never a number. Spec `version` is text too (`"1.2"`). `lastMessageAt` on message threads is epoch milliseconds (an integer) — and is owned by the ingester: do not write it.
<!-- field-shapes:end -->
