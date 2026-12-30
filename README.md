# ahp-client-ios

A native iOS client for the [Agent Host Protocol][ahp] (AHP) — Microsoft's
protocol for synchronized multi-client state over AI agent sessions. SwiftUI,
iPhone and iPad, iOS 26 and later.

> ### ⚠️ Status: working, pre-alpha.
>
> A fork of `AHPApp`, the sample app in
> [`microsoft/agent-host-protocol`][upstream], pinned to its `main` at
> `47e5e833` (spec 1.2.0, not yet tagged) ([`UPSTREAM.md`](UPSTREAM.md)).
> Upstream's app had not compiled against its
> own package since the protocol moved conversations onto chat channels
> ([`docs/deferred-upstream.md`](docs/deferred-upstream.md)); this fork is ported
> to that model. A full turn completes in the iOS 26.5 simulator against the
> sibling Python host, tool approvals included. Not yet exercised: questions
> from the agent, terminals, reconnection, the gateway.

## What it does

As inherited from upstream, plus the session settings:

- Connect to one or more AHP hosts over `ws://` or `wss://`, with reconnection
  that replays missed actions when the app returns from the background. A
  connection that still answers a `ping` is kept rather than rebuilt, and while
  one is being made the app says which stage it is at (connecting, waiting for
  the server with a running count, loading sessions, retrying)
- Resume a turn a host restart cut off: the reply ends with a **Resume** button
  that reopens the turn, and questions the turn had asked are marked withdrawn.
  The restart marker is an ahp-py `_meta` extension a stock host never sends
- A compact session list: two lines a session, a dot for working or waiting on
  you, and swipe (or long-press) to archive or delete. The filter button groups
  it by date or folder and, with several agents on one server, narrows it to
  one; what it is narrowed to shows above the list, each part a tap to remove
- Rename a session (long-press it, or the chat's **⋯** menu), and archive it to
  take it off the list without deleting it. The filter button's **Archived**
  lists those, with **Unarchive** in the same places; a search says how many
  archived sessions it found too. Delegated sessions go with their parent, and
  sending a message to an archived session brings it back. Hosts may stop an
  archived session's agent (the Claude Code host does), so the app asks first
  when it is working
- Several machines behind ahp-gateway (which lists them in root `_meta`):
  the filter menu lists each machine with the agents it runs and how many
  sessions are working there, and combines with an agent; sessions say where
  they run ("Claude · Studio"), the folder browser names machines, and a new
  chat picks its folder first, then offers only that machine's agents
- Share a session behind an ahp-gateway that knows who each person is
  (ahp-py's `sessionSharing` extension; a stock host never offers it). On a
  session you started, the chat's **⋯** menu has **Share…**, which lists who
  can see it and lets you add a person or a group with **View** (read only)
  or **Drive** (also send, steer, answer and approve), change their access,
  or swipe to stop sharing. Settings, sharing and deleting stay yours. A
  session someone else shared with you says **Shared with you** in the same
  menu. The app asks `ahp-py/sessionGrants` once per session to tell these
  apart, because the package does not keep the host's capability flags
- Automations, on a host that has them (`InitializeResult.automations`):
  **Automations** in the session list's **⋯** menu lists each one with when
  it runs and when it runs next or how its last run went. Swipe to run one
  now or delete it; tap one for its message, agent and folder, an on/off
  switch for its schedule, **Run Now**, and its recent runs, each opening
  the session it used. **+** adds one: a message, an agent and folder, and
  when it runs (by hand, once at a time, or every hour, day or weekday, or a
  cron expression of your own), plus where each run goes (a new session, or
  the last run's session) where the host offers it. A host that can check a
  definition (`validate`) does so before it is saved, and its objections are
  shown. A refused change says why
- Account usage, on a host or gateway that reports it (`ahp-py`'s `ahp-py/quota`
  extension): **Usage** in the session list's **⋯** menu shows each agent's
  account limits by machine, with how much is used, when it resets and how old
  the reading is. It reads on opening and when you pull to refresh. A number
  the host does not know is left out, never shown as zero; the Claude Code host
  learns its limits only as sessions run, so it has none just after a restart
- **Send Later…** in the chat's **⋯** menu schedules a message into the
  current chat at a time you pick: a one-time automation that targets this
  chat, offered where the host supports both (`oneTime`, `targets.chat`)
- **Summarize** in the chat's **⋯** menu: a few bullets on what was asked,
  what the agent did, where it stands and what's waiting on you, written by
  the agent's small utility model in a one-off call that adds nothing to the
  chat (upstream's `ext-model-responses` extension; the Claude Code host
  uses its Haiku-class model). Offered where the agent recommends a model
  (`x-utilityModel`) or has one that answers such calls. A model the host
  marks for these calls only (`x-isHidden`) is left out of the model pickers
- **Display fonts the host declares** (`ahp-py`'s `ahp-py/fonts _meta`
  extension). A host whose agents write in a script this OS has no font for —
  a constructed language's logograms, an icon set — names the file and the
  codepoint ranges it is for: the app downloads it over the connection's own
  `resourceRead`, checks its hash, registers it for this app alone (never the
  system), and draws the declared ranges with it so the glyphs land inline in
  the text, like emoji. A host that declares nothing changes nothing; a font
  is applied only to the ranges it was declared for. Through an
  `ahp-gateway`, every connected machine's fonts apply, and a machine that comes
  online later brings its own
- Browse sessions, and start new ones with an agent, model and working
  directory — picked from pinned or recent folders, by browsing the host's folders
  (push navigation, a filter, swipe to choose or pin; through a gateway too,
  starting from its list of machines), or typed
- A new session's **settings**, as the host describes them
  (`resolveSessionConfig`): each choice the host offers — for the Claude Code
  host, **Approvals** (Ask / Accept edits / Auto / Plan) and **Continue from** —
  appears in the New Chat sheet and is sent with `createSession`. The chat
  screen shows the approval mode it was created with; a host that allows
  changing it mid-session gets a picker instead
- Approval mode and effort per chat: where the host marks them chat-mutable
  (AHP 1.1.0; the Claude Code host does for both), the approval picker and an
  **Effort** picker change the current chat alone, and other chats keep the
  session's values
- Choose what shows under each reply (Settings → Reply Details): time
  received, duration, model, tool calls, input/output/cached tokens, in any
  order — time received by default
- Send while the agent is working: **Next** (the default tap) joins the turn
  in flight, **Later** runs after it, **Now** stops it and sends yours
  (long-press Send). Waiting messages can be cancelled; a message that joined
  a turn is shown where it joined
- Send images with a message: pick them from Photos (the picture button in
  the message box) or **paste** one copied anywhere — a screenshot, a photo,
  an image from a web page. They wait as thumbnails above what you type, each
  with a button to drop it, and a message can be images alone. Each is sent
  embedded in the message as a JPEG, shrunk to 1568 px on its long edge and
  at most 500 KB, and is shown as a picture in the conversation (tap to see
  it whole). What the agent makes of an image is up to the host; where the
  session's model says it has no vision (`supportsVision: false`), the
  picture button is hidden and Paste takes text only
- Select any part of a reply or your own message (drag the handles, as in
  Notes). **Reply** in the selection menu quotes it into the message box as a
  markdown blockquote, with a blank line to type under; replying again adds
  the next quote after what you've written. A selection stays within one
  paragraph, list item or code block
- Tool calls as cards, compact one-liners, or collapsed runs ("5 tool calls ✓")
  that expand (Settings → Tool Calls); a call waiting on you is always a card.
  A call's details show its input and output, with JSON indented and
  coloured (keys kept in the order the tool sent them)
- `/` and `@` in the message box suggest what the host offers there
  (`completions`): with the Claude Code host, its commands and skills at the
  start of a message, and files and folders of the session's project anywhere.
  A suggestion taken goes with the message as an attachment, unless you delete
  its text again. A gateway advertises trigger characters only when all its
  hosts have the same, so the app tries `/` and `@` when none are advertised
- Read an edit before you approve it: a call that proposes file edits
  (`edits`; the Claude Code host sends them) lists each file with its line
  counts, and a tap shows the diff. A finished edit's card, and any call's
  details, open the same diff. Hosts send both whole versions of a file, not a
  patch, and the app compares them; when a version can't be read any more, or
  the host sent only the new one, it says so instead of guessing
- **Changes** in the chat's **⋯** menu, where the host lists changesets: every
  file the agent changed in the session, with its diff, kept up to date while
  open. Changesets that need a turn or repository filled in (`{turnId}`, …)
  are not offered, nor are a changeset's operations or review marks
- Accept or reject a finished tool call's result, where a host asks
- A workflow run's progress, above its reply: a header with the workflow's
  name and status, each phase with its steps (label, model, status, "Waiting
  for you" when a step awaits input) and the run's token total. A step that
  has a chat opens it. The header replaces the run's phase lines. The flow
  progress is an ahp-py `_meta` extension a stock host never sends
- Browse the session's files and open them — markdown rendered, code with line
  numbers, images — from the chat's folder button; links in replies to files
  (`[a](src/a.swift:42)`, relative or absolute) open the file at that line
- Hear a phrase: a link in a reply to `say:` and the words, such as
  `[toki pona](say:toki%20pona?lang=tok)`, shows a speaker and is spoken by the
  phone when tapped (tap again to stop). `lang` is a language tag (`es`,
  `ja-JP`); toki pona, which iOS has no voice for, is read by an Italian one
  told how to pronounce each word.
  An agent only writes these if told to, in its instructions file for
  example:

  ```markdown
  When you teach or quote a phrase in another language, link it so I can hear
  it: [shown text](say:percent-encoded%20words?lang=<language tag>). The words
  after say: must be in a script a text-to-speech voice can read.
  ```
- Browse a host's files without a session (⋯ → Browse Files on the session
  list): the same browser, from the host's root — or, behind a gateway with
  several machines, from the list of machines
- Stream chat responses — markdown with headings, lists, code blocks, tables
  and quotes, reasoning, tool calls with their inputs and
  outputs
- Tool-call cards show what actually ran — the shell command, or the file,
  pattern or URL — not only the host's one-line message
- A session's other chats — side chats, forks, and the worker chat a subagent
  runs in — from the menu under the chat's title, each marked by kind and
  whether it is working. A subagent's tool result opens its chat; a worker
  chat is watched and offers the way back to the main chat; one the host marks
  steerable also takes messages while its turn runs (below). Hidden and
  archived chats are left out
- Steer a worker chat while it runs: a subagent's worker chat that the host
  can steer accepts messages only while its turn is running, and they join that
  turn. The input bar offers only **Next**; when no turn runs, the chat is
  read-only and says messages can join a running turn
- Work the agent left running after its turn — background shells and
  subagents — in a strip above the message box: a shell opens its terminal, a
  subagent its chat
- Delegated sessions: a session another session's tool call started (an ahp-py
  `_meta` extension a stock host never sends) is nested under its parent in the
  session list, and the tool call lists it as **Open session**. A delegated
  session's header links back to its parent when the parent is listed
- Answer the agent's questions and tool confirmations
- An interactive terminal (SwiftTerm)
- Microsoft dev tunnels as a way to reach a host (GitHub sign-in)

## Build

Requires Xcode 27 and its Metal Toolchain
(`xcodebuild -downloadComponent MetalToolchain`).

```bash
open AHPApp.xcodeproj
```

Try it against the sibling Python host:

```bash
python -m ahp_host --delay 0.05
```

then add the server `127.0.0.1:4321` (scheme `ws`) in the app. Behind an
[ahp-gateway](https://github.com/jackhumbert/ahp-py/tree/main/packages/ahp-gateway), use
scheme `wss`, the gateway's host, and a gateway token in the Token field — the app
sends it as `?tkn=`.

## Install on a phone from the command line

```bash
scripts/install-device.sh          # TEAM=… DEVICE=… to override
```

Builds Release, signs it with the Personal Team Xcode is signed in to and
installs it with `devicectl` (over Wi-Fi once the phone is paired). Rerun it
weekly to re-sign a free team's build. A free team allows 3 installed apps
on the phone.

## Install on a phone with SideStore

SideStore re-signs whatever it installs with your own Apple ID, so it takes an
unsigned build:

```bash
xcodebuild archive -project AHPApp.xcodeproj -scheme AHPApp -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/AHPApp.xcarchive \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
mkdir -p build/ipa/Payload
cp -R build/AHPApp.xcarchive/Products/Applications/AHPApp.app build/ipa/Payload/
(cd build/ipa && zip -qry AgentHostClient.ipa Payload)
```

Put `build/ipa/AgentHostClient.ipa` somewhere the phone can reach (iCloud Drive
works) and open it with SideStore.

To install from Xcode instead, copy `AHPApp/Config/Signing.local.xcconfig.example`
to `Signing.local.xcconfig` and set your team ID. A free Personal Team can only
create a profile once a device has been connected to this Mac.

## License

MIT, upstream's — see [`LICENSE`](LICENSE).

[ahp]: https://microsoft.github.io/agent-host-protocol/
[upstream]: https://github.com/microsoft/agent-host-protocol
