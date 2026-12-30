# Agent guide

For AI agents and humans maintaining this repository. Assume the reader starts
with zero context.

**Read first:** [`UPSTREAM.md`](UPSTREAM.md) — what this is a fork of, what is
pinned, and how to move the pin.

## Keep it generic

This repository is public. It is an app for anyone to build and point at
their own hosts, so nothing tracked may name or depend on one particular
setup: no hostnames, machine names, domains, home-directory paths, IP
addresses, tokens, employers or internal projects. Use placeholders
(`example.com`, `my-mac-mini`, `/Users/me`) in code, tests, docs *and* commit
messages — a commit message is as public as the code.

Deployment glue (service files, reverse-proxy config, one fleet's layout)
belongs in the deployment, not here. A feature one setup needs is generalised
into an option or left out.

Anything an agent needs to know about the local setup lives in
`AGENTS.local.md`, gitignored by `*.local.*`. Read it if it exists; never copy
from it into a tracked file.

## What this project is

A native iOS (iPhone and iPad) **client** for the Agent Host Protocol, in Swift
and SwiftUI. AHP is an external specification owned by Microsoft; we implement
it, we do not design it.

It began as a fork of upstream's sample app `AHPApp` and has since grown its own
features — machines behind an `ahp-gateway`, `ahp-file:` folders, file links.
The protocol layer — generated wire types, the reducers, the WebSocket transport,
`MultiHostClient` — is upstream's Swift package `AgentHostProtocol`, consumed
unmodified from GitHub. This repository owns only the app on top of it.

Its Python siblings live in one monorepo, `ahp-py`, cloned next to this one
(`../ahp-py`) and all speaking the same spec revision:

| Package | Role |
|---|---|
| `ahp-protocol` | Python wire types, reducers, conformance corpora |
| `ahp-host` | Python host — the one this app is tested against |
| `ahp-host-claude`, `ahp-host-acp` | Claude and any ACP agent as host providers |
| `ahp-client` | Python client |
| `ahp-gateway` | One endpoint in front of many hosts; the app's machine list comes from it |

`uv sync --all-packages --all-extras` there gives one venv,
`../ahp-py/.venv`, with every package installed.

Current state: **working, pre-alpha.** Ported to spec 1.2.0 (upstream `main`,
untagged); a full turn completes in the iOS 26.5 simulator against `python -m
ahp_host`, and tool approvals against `scripts/edit_host.py`. Input requests,
terminals, reconnection and the gateway are ported but not yet exercised
against a host.

The bundle ID is `com.jhumbert.agent-host-client` (upstream's
`com.rebornix.AHPApp` belongs to another developer account).

**Deferred upstream reports** live in
[`docs/deferred-upstream.md`](docs/deferred-upstream.md). Add to it when you find
one, while the evidence is in front of you.

## Sessions and chats

Since multi-chat, a session holds metadata and a list of chats; the
conversation — turns, the active turn, queued messages, input requests — lives
on a **chat** channel. `AppStore` subscribes one chat per subscribed session
alongside it (`syncChatSubscription(forSession:)`): the default, unless the
user opened another with `selectChat(_:)` (a side chat, a subagent's worker
chat) and the session still lists it. It keeps chat state in `chats` and sends
every conversation action to that chat's URI. Views read the conversation from
`currentChat` and pending questions from `currentInputRequests`, never from
the session; `isCurrentChatReadOnly` hides the message box.

Incoming actions are routed by which table their channel is registered in —
never by URI scheme or prefix, because hosts choose their own URI shapes.

## Toolchain

- **Xcode 27** (macOS 27). The project is `objectVersion = 77` and uses
  `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` with approachable concurrency;
  older Xcodes cannot open or correctly compile it.
- **Metal Toolchain** — `xcodebuild -downloadComponent MetalToolchain`. SwiftTerm
  compiles Metal shaders and the build fails without it.
- **Deployment target iOS 26.0.** Anything newer must sit behind
  `#available`, so the app keeps installing on iOS 26 devices.

## Commands

```bash
xcodebuild -resolvePackageDependencies -project AHPApp.xcodeproj -scheme AHPApp
xcodebuild build -project AHPApp.xcodeproj -scheme AHPApp \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
xcodebuild test -project AHPApp.xcodeproj -scheme AHPApp \
  -destination 'platform=iOS Simulator,name=<device>'
```

The host to test against, from `../ahp-py`:

```bash
.venv/bin/python -m ahp_host --delay 0.05
```

It listens on `127.0.0.1:4321`, which the simulator reaches directly. A
physical device needs `--allow-remote` (read that repository's security section
first) and `--token`.

Code signing for a device reads `AHP_DEVELOPMENT_TEAM` from
`AHPApp/Config/Signing.local.xcconfig` (gitignored; copy the `.example`).

## Seeing what a host actually sent

Before blaming the app for something missing on screen, look at the wire:

- **A gateway in the simulator**: Debug simulator builds read
  `AHP_DEBUG_SERVER` / `AHP_DEBUG_TOKEN` / `AHP_DEBUG_SERVER_NAME` at launch
  (`Store/DebugLaunchServer.swift`, compiled out of every other build), so a
  token reaches the app without being typed:

  ```bash
  SIMCTL_CHILD_AHP_DEBUG_SERVER=wss://gateway.example.com \
  SIMCTL_CHILD_AHP_DEBUG_SERVER_NAME="Gateway (test)" \
  SIMCTL_CHILD_AHP_DEBUG_TOKEN="$(cat .local/gateway-test.token)" \
    xcrun simctl launch <device> com.jhumbert.agent-host-client
  ```

  `.local/` is gitignored; keep tokens there, mode 0600, and never print or
  commit one.
- **A local gateway**: `scripts/local_gateway.py` puts two local hosts behind the
  sibling checkout's ahp-gateway on `127.0.0.1:4396` (no token) — see its
  docstring. Folder URIs differ between that checkout (`ahp-file:`) and the
  older gateways (`file://<machine>/`); `FolderURI` handles both, and
  `AHPAppTests/FolderURITests.swift` pins every shape.
- **A reproducible host**: `scripts/fake_bash_host.py` serves one agent on
  `127.0.0.1:4397` whose every turn replays a Claude-Code-shaped `Bash` call
  (generic invocation message, command in `toolInput`). Run it with
  `../ahp-py/.venv/bin/python`.
- **Subagents and background work**: `scripts/fake_subagent_host.py` serves one
  agent on `127.0.0.1:4398` whose every turn opens a read-only worker chat
  (linked from a `subagent` tool result) and lists it with a background shell;
  both keep running after the turn ends, then leave the list.
- **Edits to approve**: `scripts/edit_host.py` serves one agent on
  `127.0.0.1:4394` whose every turn proposes an edit and a new file, waits for
  approval, and publishes a changeset of both.
  `AHPAppTests/ChangesLiveTests.swift` drives the store against it when run
  with `TEST_RUNNER_AHP_LIVE_EDIT_HOST=127.0.0.1:4394`, and is skipped
  otherwise.
- **`/` and `@` suggestions**: `scripts/completion_host.py` serves one agent on
  `127.0.0.1:4399` with made-up commands and files, in the shape ahp-py's
  Claude host sends; its replies list the attachments a message arrived with.
  With `scripts/fake_bash_host.py` and `scripts/local_gateway.py` running too,
  the same agent is behind a gateway that advertises no triggers.
  `AHPAppTests/CompletionsLiveTests.swift` runs against both when given
  `TEST_RUNNER_AHP_LIVE_COMPLETION_HOSTS=127.0.0.1:4399,127.0.0.1:4396`.
- **Renaming and archiving**: any host will do.
  `AHPAppTests/SessionActionsLiveTests.swift` runs against
  `python -m ahp_host --port 4399` and, with `scripts/fake_bash_host.py` and
  `scripts/local_gateway.py` running too, the same host behind a gateway, when
  given `TEST_RUNNER_AHP_LIVE_SESSION_HOSTS=127.0.0.1:4399,127.0.0.1:4396`.
- **Automations**: `scripts/automation_host.py` serves the echo agent on
  `127.0.0.1:4399` with every automation capability and an in-memory store.
  `AHPAppTests/AutomationsLiveTests.swift` drives the store against it when
  run with `TEST_RUNNER_AHP_LIVE_AUTOMATION_HOST=127.0.0.1:4399`, and is
  skipped otherwise.
- **Account quota**: `scripts/quota_host.py` serves the echo agent with a
  made-up quota source and one that always fails, on `127.0.0.1:4395`
  (`--port` to put two behind `local_gateway.py`).
- **Summaries**: `AHPAppTests/ModelResponsesTests.swift`'s live suite asks
  `python -m ahp_host` (whose echo agent has a hidden utility model) for one,
  when run with `TEST_RUNNER_AHP_LIVE_HOST=127.0.0.1:<port>`.
- **What the app received**: `xcrun simctl launch --console-pty …` prints the
  app's `[AHP] Received action:` lines, one per action and channel.

## Layout

| Path | Contents |
|---|---|
| `AHPApp/Store/` | `AppStore` (the `@Observable` state container), `AHPConnection` (wraps `MultiHostClient`), server persistence |
| `AHPApp/Views/` | SwiftUI — sidebar, chat, response/request parts, input requests, terminal, tunnels, settings |
| `AHPAppTests/`, `AHPAppUITests/` | upstream's tests for the app |

Upstream's description of the app's architecture lives in
`clients/swift/AGENTS.md` in their repository, under `## AHPApp`. Parts of it are
stale — it describes `AHPConnection` as wrapping `URLSessionWebSocketTask`,
while the code uses `MultiHostClient` over an `NWConnection` transport. The code
wins.

## Rules

- **Do not patch the protocol package.** A defect in `AgentHostProtocol` is
  upstream's to fix: record it (evidence, not opinion) for reporting upstream,
  and work around it in the app with a comment pointing at the record. Forking
  the package would mean owning roughly 19,000 lines of generated types, reducers and client.
- **Take upstream's changes on purpose, not by merge.** Upstream keeps adapting
  its sample app to every spec change, and this app has diverged from it
  (gateway machines, folders, file links). On a pin bump, read upstream's app
  diff and port what applies; do not bend new features to keep upstream's
  files mergeable.
- **Commits** are conventional (`feat:`, `fix:`, `docs:` …), as in `ahp-py`.
- **If a feature is not documented, it does not exist.** A change is not
  finished until the README's claims still hold.
