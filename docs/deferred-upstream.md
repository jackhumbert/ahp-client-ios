# Deferred upstream reports

Measured defects that belong to `microsoft/agent-host-protocol`, held until they
can be filed. Two rules, as in the sibling repositories: only measured things go
in, and if one turns out to be ours, delete it rather than leave a wrong
accusation lying around.

## 1. `AHPApp` does not compile against its own package at any Swift release

**Measured** at `v0.9.0` (`60706330`), Xcode 27.0, by building
`clients/swift/AHPApp` with the package it ships beside.

The multi-chat change (`b3319ca4`, #213, 2026-06-15) moved turns, tool-call
confirmation and input requests from the session channel to chat channels and
renamed the types (`SessionTurnStartedAction` → `ChatTurnStartedAction`,
`SessionInputAnswer` → `ChatInputAnswer`, …). The package was regenerated; the
app's store and views were not. Later commits touched the app
(`271edac3`, `80454fd0`, `b4016c0e`) without restoring the build, which is
consistent with no CI job building it.

Every Swift tag (`v0.5.2` … `v1.0.0`) postdates #213, so there is no release at
which the app and package agree. **Still present at `v1.0.0`** (`5f16d81b`):
the app still names `SessionInputAnswer`, `session.turns` and
`sessionTurnCancelled`, and no workflow builds it.

Symptoms at `v0.9.0`, first compiler pass: `cannot find type
'SessionInputAnswer'`, `SessionSummary has no member 'workingDirectory'`,
`switch must be exhaustive` over the open unions' new `.unknown` arm, and
`cannot convert 'String' to 'Int'` on `modifiedAt` (now ISO 8601). Fixing those
exposes the rest: `session.turns`, `sessionTurnCancelled`,
`sessionToolCallConfirmed` and `CreateSessionParams.model` no longer exist.

The port in this repository (commit "feat!: port to multi-chat") is the
evidence of what the app needs; it could be offered upstream as the fix.

**Suggested fix upstream:** add `xcodebuild build` of `AHPApp` to the Swift CI
workflow.

## 2. `TerminalLifecycleState` is a closed union

**Measured** in `Generated/State.generated.swift` at `v0.9.0`: its
`init(from:)` throws `DecodingError.dataCorruptedError` on any `status` other
than `running` / `exited`. Every other open union in the same file decodes an
unknown discriminant to `.unknown(AnyCodable)` and re-encodes it verbatim
(`48112b2c`, "swift: preserve missing open-union discriminants").

Consequence: a host that adds a terminal lifecycle status makes every terminal
snapshot from it undecodable in the Swift client, not just unrendered.
**Still present at `v1.0.0`** (`5f16d81b`).

Not yet reproduced against a live host — this is a reading of the generated
decoder. Confirm with a unit decode of `{"status": "suspended"}` before filing.

## 3. `SnapshotState` reports the wrong type's decoding error

**Measured** at `v0.9.0`, 2026-09-26, through the gateway. `SnapshotState`'s
`init(from:)` (`Generated/State.generated.swift`) tries each state type with
`try?` and falls back to `try RootState(from:)`, so when nothing matches, the
error that surfaces is always RootState's. A chat snapshot with one turn
missing the required `Message.origin` (a host bug, fixed in
`ahp-py` `24a590f`) showed up in the app as
``keyNotFound: 'agents' … Path: snapshot.state``. Decoding the same JSON as
`ChatState` directly gave the real error: `keyNotFound: 'origin'`, path
`turns[0].message`.

Consequence: any out-of-spec field in any non-root snapshot is reported as a
missing `agents`, which points at the wrong channel entirely. **Still present
at `v1.0.0`** (`5f16d81b`), which adds `CanvasState` to the same `try?` chain.

**Suggested fix upstream:** pick the arm from `Snapshot.resource` (or keep the
closest arm's error) instead of reporting the last fallback.

**Fixed upstream** by `d85281d6` (#590), which picks the arm from the
resource's URI scheme — and that fix is §4.

## 4. `SnapshotState` drops every session whose URI is not `ahp-session:`

**Measured** at `main` @ `47e5e833`, 2026-12-14, by decoding a session snapshot
whose resource is `claude:/s1` (`AHPAppTests/SnapshotKindTests.swift`).
`SnapshotState.decode(resource:from:)` (`Generated/State.generated.swift`,
since `d85281d6`) switches on the scheme: `ahp-session` decodes a
`SessionState`, and any scheme it does not list is kept as `.unknown(AnyCodable)`,
which the state mirrors ignore.

But `CreateSessionParams.channel` is client-chosen — the spec's own doc comment
says "client-chosen, e.g. `ahp-session:/<uuid>`" — and VS Code, ahp-host
(forks, automation runs), ahp-gateway, ahp-client and this app all name
sessions `<provider>:/<uuid>`. Every one of those sessions' snapshots arrives
`.unknown`: the session never loads, and nothing reports why.

Consequence: with no workaround, an app on this package shows no session from
any host it is actually used with. `AppStore.applySnapshot(_:as:)` decodes the
raw state as the kind the app subscribed to (`Store/SnapshotKind.swift`), the
way the spec's reducers already route actions — by channel, not by scheme.

**Suggested fix upstream:** either require `ahp-session:` for session URIs in
the spec (a breaking change for every existing session), or let the subscriber
say what it subscribed to — e.g. an `AHPClient.subscribe` that takes the
expected kind — and fall back to shape for schemes the table does not know.


## 3. `InitializeResult._meta` never reaches a `HostHandle`

**Measured** at the pin this repository resolves (`47e5e833`,
`Package.resolved`), `AgentHostProtocolClient`.

The generated wire type carries the extension slot — `public var meta:
[String: AnyCodable]?` on `InitializeResult`
(`Generated/Commands.generated.swift`, "implementation-specific extension
metadata advertised by the host"). But `HostRuntime.connect` copies only the
typed fields into the runtime state (`state.automations = init1.automations`,
`state.completionTriggerCharacters`, …), and `HostHandle` has field for none of
them either — so a host's namespaced `_meta` capability (ahp-py puts display
fonts there, `ahp_protocol.ext.fonts`; the VS Code client reads its own key the
same way) is invisible to any app built on `MultiHostClient`. The host would
have to put a font list into a typed `InitializeResult` field for this client
to see it, which is exactly what the `_meta` contract exists to avoid.

This app works around it by reading `_meta` from the `initialize` reply as it
passes through the app's transport wrapper (`OpenReportingTransport` in
`AHPConnection.swift`). Asking again with a second `initialize` is not an
option: ahp-gateway answers it "already initialized". ahp-gateway also puts its
hosts' fonts in the root snapshot's `_meta`, since a `reconnect` result has none
of its own; the app reads both (`AppStore.syncFonts(afterReconnect:)`).

**Suggested fix upstream:** add `meta: [String: AnyCodable]?` to `HostHandle`
and copy `init1.meta` into it in `HostRuntime` beside the typed fields.
