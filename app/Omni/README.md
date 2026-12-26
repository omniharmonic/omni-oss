# Omni

The native client for **Omni**, a personal agent (Hermes, reached through the Prism Server's
Omni gateway, `/api/omni/*`). macOS first; the same SwiftUI code compiles for iPhone and iPad.

Bundle id `com.example.omni` (change it, and set your own `DEVELOPMENT_TEAM`, before signing) ·
macOS 26 / iOS 26. Push: Debug signs for the APNs sandbox, Release for production; push needs
your own APNs key on your Prism server (`OMNI_APNS_TOPIC` = your bundle id).

This document was written for the original install and still names its paths in places
(`~/dev/...`, `swift/Omni`). In this repository the app is `app/Omni` and PrismKit comes from a
Prism checkout (see the top-level README).

## Run it on your Mac

You need two things running: the laptop dev backend, and the app.

1. **Start the dev backend.** In Terminal:
   ```bash
   cd ~/dev/prism-omni-dev/apps/server     # any Prism checkout with apps/server/.env.dev
   scripts/omni-dev.sh                     # leave it running; Ctrl-C stops it
   ```
   It starts a stub Hermes and a dev gateway on `http://127.0.0.1:8797`. The first start
   also builds the web app (about a minute) — the browser sign-in page needs it. Every
   executor is off, so nothing can be sent. (Details: `docs/omni-module.md` § Developing against a stub
   Hermes.)
2. **Open the project.** `open swift/Omni/Omni.xcodeproj` (in this checkout).
3. In Xcode's toolbar choose the **Omni** scheme and **My Mac**, then press **Run** (⌘R).
   The first build takes a minute.
4. The app shows **Welcome to Omni** with `http://127.0.0.1:8797` filled in (on the Mac and
   in a simulator; on a real iPhone or iPad the field starts empty — type your server's
   address). Press **Continue**. The address is remembered from then on.
5. Press **Sign In**. Your browser opens the dev gateway.
6. **Sign in as the dev owner** in the browser: your dev password, or ask for the email
   link — on the dev server no email is sent; the link is printed, in a box, in the
   Terminal window from step 1 (open it in the same browser). Then press **Approve** on the
   page that names "Omni on <your Mac>".
7. Omni comes to the front, signed in. The browser tab says "Signed in"; the tab you
   started on, if it is still open, says "You're signed in" — both can be closed. Press ⌘N and type something. To see the scripted
   behaviours, put a marker in the message: `stub:approval`, `stub:slow` (then ⌘. to stop),
   `stub:followup`, `stub:error` — the full list: `scripts/omni-dev.sh scenarios`.

Sign out: Omni → Settings (⌘,) → Sign Out. The server address is remembered.

**When something fails:** Omni → Settings (⌘,) → **Diagnostics** (development builds only)
lists the app's last 200 requests — time, method, path, status and the server's error code;
no sign-in token, no message text. **Copy All**, and paste it.

If macOS asks whether Omni may use your **login keychain**, allow it: a development build
keeps its sign-in there (see "Decisions" below).

## What it does today

- **First run in any order**: "I don't have a Prism server yet" on the welcome screen says what
  is needed and links to the download. An address that answers but can't be used gets its own
  screen (not a Prism Server / too old / Omni not set up). After sign-in, `GET /api/omni/health`
  decides whether the agent needs setting up (whole screen) or is only not answering (banner).
  Wording lives in `OmniCore/Support/SetupGuide.swift`.
- **Server and sign-in.** First-run server address (validated; the dev gateway is the
  default in Debug builds only, empty in Release), a credential-free check that it is an
  Omni server, device sign-in through the system browser (loopback redirect on the Mac,
  `ASWebAuthenticationSession` on iOS), the token in the Keychain, sign out (revoke +
  forget), a "Can't connect" screen with Try Again, and a confirmed 401 → back to sign-in
  on the same server.
- **Threads**, grouped by state in the product spec's words: Needs you · Working ·
  Waiting · Scheduled · Done. Search, New Chat, unread dots, pull-to-refresh, loading and empty
  states. A thread the agent no longer has is shown dimmed as "No longer available";
  opening it says so once (no retries) with **Remove from List** and **Check Again**. Any
  thread can be archived from its row's menu (right-click).
- **One bar everywhere.** Every top-level screen and every thread has **Voice** and **New
  Chat** at the trailing end of its bar (on iPad and Mac the content's bar, so they stay when
  the sidebar is put away). Settings: the leading button on iPhone's Today, Needs you and
  Threads; the sidebar's bar on iPad; Omni → Settings (⌘,) on the Mac. Lists refresh by
  pulling down on iPhone and iPad; the Mac keeps a Refresh button and ⌘R.
- **Thread view.** History, answers drawn as markdown blocks (headings, lists, quotes, code,
  rules, tables, links — `MarkdownBlocks` + `MarkdownText`, Foundation's parser; pictures and videos Omni saved into the vault, `![title](/api/attachments/a_…)` or `[▶ title](…)` on their own line, drawn inline by `MediaView` with the device bearer — tap a picture for full size and Share; a gone one says so), a composer (Return sends, Shift-Return starts a new line; one rounded box with the text on top and, under it, the conversation's model chip beside Send — the chip is the only place to choose the model, is hidden when the server offers no choice, and its list is read again when the app comes back to the front),
  live streaming, tool chips, record cards that open the note in Prism, Stop, plain-language
  errors, automatic re-attach, and agent-initiated messages arriving on an open thread.
- **Approvals**, as a card in the thread and in **Needs you**: every field and the whole
  text of what would be sent; Send / Edit / Revise / Cancel Draft. Send is not offered when
  the draft does not match the server's fingerprint. Send asks for Touch ID or your
  password first.
- **Needs you** has three sections: Decide (Omni's cards: what it understood about an email,
  invite or task, with two to four ways to handle it; one tap starts the work, or write
  "Something else…"), Approve (drafts ready to send, exactly as the approval card) and In
  motion (Omni working, or waiting on someone else). Later and Not needed take a card away.
  Nothing is sent by choosing an option; a draft waits for Send. The proactivity dial and the
  nudge audit are in Settings → Attention.
- **Today** reads the day’s agenda and tasks, names unavailable sections, and keeps
  previous content when refresh fails. **Recurring** creates and edits guarded local agent
  jobs, dispatches Run Now, and manages schedules; legacy script runners remain read-only.
- Mac keys: ⌘N new chat · ⌘F search · ⌘. stop · ⌘R refresh (whatever the window shows) ·
  ⌘, settings.
- **iPhone and iPad.** iPhone: tabs Today · Needs you · Threads. iPad: the Mac's sidebar
  beside the content, in portrait too; a narrow iPad window gets the iPhone's tabs. The
  keyboard has a Done button and goes away when the conversation is dragged; every screen
  reflows at the largest text sizes.

Conversational voice uses local Apple/Parakeet transcription with Hermes text streaming,
speech output and explicit interruption. Completion push, contextual source navigation,
nudges and biometric privacy lock are implemented. Voice hardware/quality acceptance and
extended record/context inspection remain separate follow-ups; installed local skills have a revision-checked editor in Settings, with linked sources read-only.

## Layout

| Path | What |
|---|---|
| `Package.swift` | SwiftPM package; depends on `../PrismKit` by path |
| `Sources/OmniCore` | View models, stores, navigation state, plain-language errors. No SwiftUI. Everything behind protocols (`OmniService`, `SessionAuth`, `ServerProbe`), so it is tested with fakes |
| `Sources/OmniUI` | The shared SwiftUI screens |
| `Sources/OmniSmoke` | A command-line walk through the same calls, against the dev gateway |
| `Tests/OmniCoreTests` | 260 tests, no network |
| `Tests/OmniUISnapshotTests` | Draws every Mac screen off-screen from sample data (PNGs); checks the app's colours for contrast |
| `UITests/` | XCUITest: the walk through every screen on iPhone and iPad (and the Mac), the accessibility audit — see [TESTING.md](TESTING.md) |
| `Scripts/` | `smoke.sh`, `uitest.sh` (UI tests + screenshots), `check-release.sh` (the test sign-in is not in a Release build), `gallery.sh` |
| `App/`, `Support/Info.plist`, `Omni.xcodeproj` | The thin app target (one file) and the UI-test target |

## Build and test from Terminal

```bash
cd swift/Omni
swift build
swift test
xcodebuild -project Omni.xcodeproj -scheme Omni -destination 'platform=macOS' build
xcodebuild -project Omni.xcodeproj -scheme Omni -destination 'generic/platform=iOS Simulator' build
Scripts/smoke.sh        # needs the dev backend from step 1 running
Scripts/uitest.sh iphone   # the UI tests on a simulator, with screenshots (TESTING.md)
Scripts/check-release.sh   # the test-only sign-in path is not in a Release build
```

**TestFlight.** Raise `CURRENT_PROJECT_VERSION` (every upload needs a new build number), then
on the laptop that holds the Apple Distribution identity:

```bash
ASC_API_KEY_ID=<key id> ASC_API_ISSUER_ID=<issuer id> Scripts/testflight.sh --upload
```

It archives, re-signs with the "Omni App Store" profile (`Support/ExportOptions.plist`),
refuses an export not signed for production push, then validates and uploads. The "Owners"
internal group gets every build once App Store Connect has processed it.

Testing in full — the UI tests, the screenshot gallery (`qa/screenshots/omni/`), the Mac
snapshots, and what still needs a person: **[TESTING.md](TESTING.md)**.

`Scripts/smoke.sh` signs in the way the app does (PrismKit, client `omni-native`, both the
Mac loopback redirect and the iPhone `omni://auth/callback` redirect), then creates a
thread, streams a turn, cancels `stub:slow`, receives `stub:approval`, decides (the answer
is "sending is switched off"), edits, cancels, reads Today and jobs, and checks the 401
path. It then does what each screen does on appearing, through the app's own view models:
one thread from every sidebar group, the Needs you badge, Today, Recurring, ⌘R on each,
search; `stub:error`, `stub:drop`, `stub:truncate` and a refused chat request end in plain
words and the thread still works; every thread from an earlier run opens or says it is no
longer available (and one is removed); the sign-in is repeated with the callback arriving
twice and the other browser tab resuming after Approve; and the diagnostics list is checked
for the run's failures and for secrets. `OMNI_SMOKE_EXPECT_EMPTY=1`, `OMNI_SMOKE_EXPECT_OLD=1`
and `OMNI_SMOKE_EXPECT_GONE=1` make it fail unless the backend is empty, holds older threads,
or holds threads the stub has forgotten (`OMNI_DEV_RECONCILE=0` after deleting the stub's
state file). It prints PASS/FAIL per step and every difference
between PrismKit's models and the gateway's JSON. The browser step is played with a
ten-minute dev-owner session row the script adds to the dev database and removes again
(the same dev tooling `omni-walkthrough.ts` uses). It refuses anything but
`http://127.0.0.1`.

## Rules the code keeps

- **A stream that ends without a `result` proves nothing.** The thread is read again and,
  while it still names an active turn, the stream is attached again from the last event
  seen (`ThreadModel.follow`).
- **One `Idempotency-Key` per press.** A retry after an unclear outcome resends the same
  key — for a message (`ThreadModel`) and for an approval decision (`ApprovalCenter`).
  Creating a thread and editing a draft have no key on the server, so they are never
  retried automatically: the list is read instead.
- **`decide` and `editApproval` are called only from a tap.** Nothing in OmniCore calls
  them on its own.
- **Send is refused locally on a digest mismatch**, and never offered.
- **Outcomes are stated as they are:** executor off → "Sending is switched off on this
  server — nothing was sent"; `failed` → provably not sent; `unknown` → may have been
  sent, check first.
- **A sign-in is never started by the app itself.**
- **After a sign-in attempt, the screen follows the stored token.** A token in the Keychain
  means signed in, whatever the attempt reported last; "sign-in failed" is only shown when
  there is none.
- **A 404 on a thread is final until the person asks again.** Not retried by a notice, a
  reconnect or coming back to it.
- **The diagnostics list never holds a token, a header, a query string or a body.**

## Decisions made where the docs were silent

- **The app's bundle id can take a suffix** (`OMNI_BUNDLE_SUFFIX`, empty by default). The UI
  tests build `com.example.omni.uitest`, so the copy under test runs beside the Omni you
  use and never touches its sign-in or settings.
- **Text colours are the app's own** (`Sources/OmniUI/Colors.swift`): the system's orange,
  red, blue and secondary grey measure 2:1–4:1 as small text on white; these are 4.5:1 or
  better, computed in `ContrastTests`.
- **The Xcode project is committed, hand-written.** XcodeGen is not installed on the
  laptop, and nothing was installed for this. `Omni.xcodeproj` is one multi-platform target
  using Xcode's folder-synchronised group for `App/`, so adding a file to `App/` needs no
  project edit; everything else is in the Swift package. If XcodeGen is adopted later, a
  `project.yml` can replace it.
- **Debug builds keep the token in the login keychain on macOS**
  (`useDataProtectionKeychain: false`), because a build without a provisioned application
  identifier cannot use the data-protection keychain. Release builds use it.
- **No App Sandbox yet.** Hardened runtime is on. The sandbox (with the network client and
  server entitlements the loopback redirect needs) comes with the TestFlight setup.
- **Release builds have no default server address.** The docs name none.
- **"Needs you" is the approvals list.** The spec puts approvals and nudges in one queue;
  nudges arrive in M3. "Recurring" is the jobs list.
- **Edit changes wording only** (subject, body, title, description, a tweet's text).
  Recipients, times and amounts are changed by asking Omni to revise.
- **Send asks for Touch ID / Face ID / the device password** (integration-contract.md § 6).
  On a device with no passcode at all, a Debug build lets the send through; a Release
  build refuses.
- **Tool chips of a finished turn come from Hermes' stored messages.** The dev stub stores
  none, so chips show while a turn streams and are gone after it.

### Branding and conversation history

The app icon and Settings mark use the owner's supplied 2026-06-29 artwork unchanged,
with standard PNG sizing for iPhone/iPad and Mac. The same image is available to web
clients at `/omni-icon.png`; Prism's separate branding is unchanged.

An imported conversation with no persisted Omni state is grouped under
“Conversations”, rather than asserting that it is waiting or completed. The server
preserves stored history and state; active Omni turns and pending approvals still take
precedence, and all persisted states, including an owner-selected Waiting state, remain. Hermes' current persisted session
API does not prove that an external CLI/cron turn is idle, so message age and old assistant
text are not used as completion evidence. This is a display correction, not a history
migration or cancellation of work.

For Mac hardened-runtime signing, retain `com.apple.security.device.audio-input = true`
from `Support/Omni-macOS.entitlements` alongside the verified production APNs, app/team
and Keychain entitlements. Earlier signing sidecars lacking audio input must be updated,
not reused unchanged. Permission copy now describes explicit conversational recording
and on-device transcription. Microphone/speech permission and actual capture remain
physical acceptance checks.

## Conversational voice

The Voice toolbar action opens a centered glass panel in a conversation, or a new
voice composer from the main interface. Opening it does not record or create a thread;
the first Send Voice creates the conversation and keeps its voice controls open.
Apple and Parakeet speech remain local, with explicit Speak and Send Voice controls. First use requests microphone/speech permission and may download
models. Audio is temporary and deleted after transcription or cancellation; only the
recognized text is submitted to the ordinary Hermes turn stream. The transcript remains
visible and failures use the existing chat retry path.

The experimental "Omni narrates its work" voice setting (off by default) has Omni say what it is about to do, work, then report back; with it off, voice behaves as before.
With it on, words you speak while a turn runs are held ("I'll get to that next."), never cancel or steer the turn, and are sent once it ends; the mic stays off while words are held.

Which engine and voice speak Omni's replies is one setting for every device, kept on the paired server: Voice & Playback → "Omni voice is powered by" lists each engine the server declares with its voices, a preview button per voice, and the fallback order in plain words (the chosen engine, then the next engine, then Apple on this device). An engine that is not working is listed greyed out with the reason. The app has no per-engine code: audio type, limits, streaming and passage sizes come from the server's catalog (`docs/omni-module.md` § Voice engines). Per device there are only: "Use only this device's Apple voice", the Apple fallback voice and rate, and the recognition engine. Every engine is local (the paired server or the Mac Studio); there is no cloud voice.

The experimental "Stream speech" setting (On this device; shown when the engine that would speak streams audio the player accepts; off by default) plays replies as the engine renders them: the reply passages use the streamed route and play progressively (on the echo-cancelled engine when "Interrupt by speaking" is on, otherwise on a small output-only player). Cues, the cue cache and voice previews stay buffered. A passage that cannot start streaming falls back to the engine's buffered audio, then Apple, for that passage only; a stream that breaks after audio started keeps what was heard and moves on. With it off, the stream route is never called. It applies from the next reply.
On the output-only player a streamed passage is handed over a few seconds at a time and watched (`StreamedPassagePlayback`, `StreamPlaybackFeed`): an engine far faster than real time delivers a whole passage in one burst, and audio queued in a player whose engine then stops (a route change, an interruption, the app returning from the background) used to be neither heard nor completed, leaving the reply silent until the session was restarted. Now the player is restarted and the unheard audio played again (twice at most); if that fails the reply stops with a visible message instead of silence.
Every answer passage leaves one content-free record on the device (`Caches/OmniVoiceDiagnostics/passages.json`, newest 200, one day): engine id, passage index, `stream`/`buffered`/`apple`, bytes, audio received and heard in ms, wall time, restarts, underruns and outcome. No text, voice, thread or request ids.
Every way of starting voice opens the conversation view when "Conversation view" is on: a thread's Voice button (in that thread) and everything else, which starts a new voice conversation (the Voice button on a list or toolbar, Talk to Omni from Shortcuts or the Action button, the Mac hotkey and menu bar, Hey Omni). Voice opens as a hands-free conversation unless this device chose otherwise: "Conversation view" is on and turn taking is Automatic with a 1-second pause (a device that already chose Think aloud, a pause, or turned the view off keeps its choice; one already on Automatic keeps its 12-second pause). "Wait after speech" offers Off, 1, 2, 4, 8, 12 and 20 seconds. Off sends as soon as on-device speech detection hears you stop (half a second of silence: one silent detector frame is the gap between words). With a pause of 2 seconds or more, a 3-second "Sending in 3…" countdown follows the pause unless "Countdown before sending" is turned off; a 1-second pause or Off never counts down, because the point of a short wait is to answer promptly and the countdown would triple it. The view shows "Pause when you're done. Or tap the circle to send now."; tapping still sends at once. "Conversation view" replaces the panel in a thread with a full-screen voice view: live captions of what you say and what Omni says, and name-level markers for what Omni is checking; "Talk while Omni speaks" (off by default, shown only with it on) keeps the microphone on while Omni works and speaks, using on-device echo cancellation. Both apply from the next session; with both off, voice is the panel as before.
In conversation view, cutting in or resuming while a turn runs never stops it: speech stops, your words are held ("I'll get to that next.") and sent once the turn ends.
With "Talk while Omni speaks" off (no echo cancellation), tap the circle to cut in.

New assistant sentences are spoken as the live stream arrives; Mute cancels queued
speech and Interrupt and Speak cancels the active turn before starting another capture.
Leaving the screen, becoming inactive, or an iOS audio interruption stops microphone
capture and speech, including a pending permission request. No always-listening or
background capture is enabled. At the two-minute limit, capture stops and transcription goes into the editable draft; it is never automatically sent. Existing V0
benchmark replay remains paced; conversational transcription feeds captured audio
without replay delays. Personal speech quality and physical microphone/playback
acceptance remain to verify on each device.

Composer keys: Return sends on Mac, iPad and iPhone (the software keyboard shows Send). Shift-Return inserts a line. Pasted multiline text and input-method composition remain editing operations. On iOS, Hide Keyboard is a 44-point composer control rather than a floating keyboard toolbar. Notification-icon acceptance still requires a physical banner check; the v4 built bundle contains phone/iPad AppIcon metadata and compiled renditions.


### Talk to Omni shortcut

In Shortcuts, choose Omni → **Talk to Omni**. On a supported iPhone, assign that
shortcut in Settings → Action Button → Shortcut. On iPad, add the shortcut to the
Home Screen or a Shortcuts widget; on Mac, assign it a keyboard shortcut in Shortcuts and keep Omni’s main window open
(closed-window reopening has not been implemented or verified).
System availability and assignment depend on the device. The shortcut brings Omni
forward and starts listening once sign-in, the app privacy unlock, the main scene and
microphone/speech permission are ready. Sign-in and privacy unlock still require your
normal interaction. The request expires after one minute; invoke it again if setup takes
longer. Permission denial or an inactive permission prompt leaves the Voice panel ready for a
manual retry: tap **Speak** after returning to Omni. A canceled prompt cannot start
recording later.

Repeated presses keep an active conversation open without restarting recording or
interrupting a spoken reply. Use **Interrupt and Speak** to interrupt deliberately.
Typed drafts stay editable and prevent automatic capture. Closing Voice, leaving its
screen, signing out, locking, or becoming inactive after entry cancels the activation.
The regular Voice toolbar action continues to open the panel and wait for **Speak**.
Hardware activation, cold launch and permission prompts need physical device acceptance.
