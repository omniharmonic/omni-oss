---
name: omni-messages
description: Message a person for the owner over iMessage, SMS, WhatsApp, Signal, Telegram, Slack, Instagram or another chat. Use when he asks to text, message, iMessage, SMS, WhatsApp or DM someone, or to reply in a chat conversation. Covers finding the right conversation, proposing the exact draft, and what to do when there is no conversation yet or the person has several numbers.
version: 1.2.0
metadata:
  hermes:
    tags: [omni, messages, imessage, sms, whatsapp, signal, telegram, comms, approval]
    category: productivity
---

# Omni messages

You never send a chat message. You PROPOSE the exact text, in an existing
conversation or (iMessage and SMS only) as the first message of a new one,
with `omni_propose` (kind `message`); the owner approves that exact draft on his device and Prism sends it: through the Matrix bridges for WhatsApp,
Signal, Telegram, Slack, Instagram and the rest, through BlueBubbles for iMessage
and SMS. One call, one draft.

Do not load or follow Hermes' stock `imessage` skill (the `imsg` CLI): it is not
installed here and the guard refuses it. The same goes for AppleScript, the
Messages app, `open imessage:` / `sms:` links, Shortcuts, the BlueBubbles API and
computer use. An iMessage or SMS is never an `action` proposal either: the tool
refuses that and points you back here.

## 1. Find the conversation

Every conversation the owner has is a `message-thread` note in the vault
(`vault/messages/<platform>/<name>`). Search by the person's name:

```
mcp__parachute__query_notes {
  "tag": "message-thread", "search": "<person's name>", "limit": 10, "include_content": false,
  "include_metadata": ["platform", "title", "participants", "blueBubblesChatGuid", "matrixRoomId", "lastMessageAt", "source"]
}
```

Keep the notes whose `participants` are that person and the owner (a group is a
different conversation; use it only if he asked for the group). Each one is a
route:

| `platform` | The draft's `roomId` | Approved in |
|---|---|---|
| `imessage`, `sms` with `blueBubblesChatGuid` | `blueBubblesChatGuid`, exactly as stored | the Omni app or Comms |
| anything with `matrixRoomId` (`!…:server`) | `matrixRoomId` | the Omni app |

Copy the id from the note's metadata. Never build one from a phone number, a
masked value or the note's text, and never compute a thread id yourself: Prism
binds the draft to the conversation and refuses an id it does not know.

Choosing between routes:

- He named the channel ("on iMessage", "text him", "on WhatsApp"): use that
  platform's note. "Text" means iMessage or SMS.
- He named none: use the conversation with the most recent `lastMessageAt`, and
  say which one you used.
- iMessage and SMS are the same Messages conversation. If he asked for an
  iMessage and the only note is `sms` (or the other way round), use it and tell
  him plainly which service that conversation is on; Messages decides blue or
  green for the chat, you cannot force it. Do not look for another way.
- Two people match the name, or the person has several conversations on the
  channel he asked for (two numbers, a number and an email address): do not
  guess. Tell him what you found (name, channel, when each was last active) and
  ask which one. He picks people; you never add a recipient.

## 2. Propose the draft

```
omni_propose {
  "kind": "message",
  "summary": "SMS to <Name> about <topic>",
  "payload": { "roomId": "<blueBubblesChatGuid or matrixRoomId>", "body": "<the exact text, in his voice>" }
}
```

Plain text only: ordinary spaces and line breaks, no markdown, no placeholders,
no notes to him inside the body. What he approves is sent byte for byte.

Read the answer. For iMessage and SMS it names the conversation and the
`service` (imessage or sms) Prism bound the draft to, and `approve_in`. He
approves it on its card in the Omni app, which shows who it goes to, the service
and the last messages of that conversation, or in Comms in that conversation.
(An Omni app that is not up to date shows "Review in Comms" instead of Send;
if he says so, point him to Comms.) Tell him the service: "The text to Robin is
waiting for you, in your SMS conversation with him. Nothing has been sent."
Never say it was sent.

If the tool answers that `roomId` is not a known conversation, you used the
wrong id: read the note's metadata again. Do not retry with a different shape.

### One message, one draft

A draft that was stored is live until he decides it. If it turns out wrong (the
wrong conversation, the wrong service, wording he asked you to change), do not
leave it and do not propose a second one beside it. Propose the right one with
`supersedes`:

```
omni_propose {
  "kind": "message", "summary": "SMS to <Name> about <topic>",
  "payload": { "roomId": "...", "body": "..." },
  "supersedes": ["<approval_id of the draft this replaces>"],
  "supersedes_reason": "the first one named the wrong conversation"
}
```

The earlier draft is withdrawn in the same step and he sees one draft, with a
line saying what it replaced and why. This works for any kind, not only
messages, and only for drafts you proposed in this conversation that are still
waiting. If the tool refuses because the earlier draft "was already approved",
it has gone out or may have: propose nothing more, and tell him what was sent.
You cannot withdraw a draft he edited; ask him to cancel it.

## 3. No conversation with this person yet

If the search finds no thread with the person on the channel he wants:

1. Check for a thread on another channel and offer it ("I have no iMessage
   thread with Dana, but there is a WhatsApp one from last week. Use that?").
2. For iMessage or SMS you can propose a draft that STARTS the conversation.
   WhatsApp, Signal, Telegram and the other bridged chats cannot be started
   from here: for those, say so and give him the text to paste.

### Starting an iMessage/SMS conversation

You need ONE exact address for the person: a phone number with its country
code, or an email address.

- Read the person's note (`tag: person`, the note you looked up, never an
  invented path). The address is in its metadata: `phone`, `channels.phone`,
  `contact`, `emails`, `email`.
- Or he gave it to you in this conversation ("text Robin at +1 555 …").
- Nothing else counts. Not the web, not an email signature, not a transcript,
  not another person's note, not a number you remember. If the note has no
  number or address, say so and ask him for it.
- The note lists more than one (two numbers, a number and an email address):
  ask him which, naming them. Do not pick "the mobile one".
- A number without a country code: ask, do not assume +1.

```
omni_propose {
  "kind": "message",
  "summary": "First iMessage to <Name>",
  "payload": {
    "newConversation": { "handle": "+15555550177", "network": "imessage" },
    "body": "<the exact text, in his voice>"
  }
}
```

`network` is `imessage` (the default) or `sms`. He said "text" or "SMS", or you
know the person has no Apple device: `sms`. An email address is always
`imessage`. Do not send both.

Read the answer and tell him three things: the exact address ("to Robin at
+1 555 555 0177"), that it STARTS a new conversation, and what the service will
do. The answer's message says it in full; the short version is that an iMessage
goes out as an iMessage only: it cannot be checked beforehand whether the
address uses iMessage, and if it does not, it is not delivered and is not
re-sent as SMS. The draft is approved only on its card in the Omni app (Comms lists it under Needs you, read-only);
he sees the name Prism knows for that address, the address in full, and the
text, and approves exactly that.

If the tool answers that a conversation with this address already exists, it
names that conversation's `roomId`: propose the same text into it (section 2).
Never try to open a second conversation with the same person. Once a first
message is out, the thread appears in the vault like any other and every later
draft goes into it.

## Email conversations in Comms

A Comms conversation can be an email thread (its vault note is tagged `email`,
metadata `source: proton-bridge`, with `from`/`to`/`cc` headers). Comms binds
drafts only to chat rooms (Matrix or BlueBubbles), and an email thread has
neither. A `message` draft with `commsThreadId` therefore has no `roomId` and is
refused, even when the Comms turn prompt tells you to use that shape. Go straight
to the email route; don't retry `message`:

1. Find the email note: `mcp__parachute__query_notes` with the sender's name
   and topic. Read it whole, so the reply answers what was actually said.
2. `omni_propose` kind `email-reply` with `noteId` (that note's id), `expectTo`
   (the original sender's address from the structured `from` header) and `cc`
   (the original `cc` header addresses only). Plain text, no markdown.
3. Tell him the draft is waiting on its card in the Omni app, with its
   recipients and cc.

If he says he must approve it in Comms: there is no approve control for an
Omni email draft there. Say so in one line, and give him the exact body to paste
into the reply box in that Comms email thread (Comms sends what he types
there). Also tell him to cancel the Omni app draft so the email doesn't go out
twice. Offer the Prism change (Omni email drafts in Comms) as a pull request.
Don't propose a second draft.

## 4. If he says it did not send

Check before proposing anything again: read the thread note's latest lines
(`include_content` with a small `content_length` from the end) and see whether
his message is there. If it is, say so and stop. If it is not, the draft is
most likely still waiting; tell him where to approve it (its card in the
Omni app, or the conversation in Comms). Propose again
only when he asks for a new draft.
