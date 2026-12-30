"""Test-only host: every message proposes file edits and waits for approval.

Nothing on disk is touched; the files exist only in this process. Each turn asks
to edit one file (two hunks, a long line), then creates one, publishes both in
the session's changeset, and says how it was answered. Serves 127.0.0.1:4394.
"""
import asyncio

from ahp_host import Host, LoopbackSingleUserPolicy
from ahp_host.provider.base import (
    AgentInfo, AgentSessionContext, ModelInfo, ToolConfirmation, TurnSink, UserMessage,
)
from ahp_host.provider.changes import Changeset, FileChange
from ahp_host.ws import serve_websocket

FOLDER = "file:///repo/src"


def _source(turn: int) -> str:
    lines = [f"def step_{i}():\n    return {i}\n" for i in range(1, 21)]
    if turn:
        lines[1] = f"def step_2():\n    # turn {turn}\n    return 'two'\n"
        lines[15] = "def step_16():\n    return " + " + ".join(str(n) for n in range(40)) + "\n"
    return "\n".join(lines)


class S:
    def __init__(self, ctx: AgentSessionContext):
        self.ctx, self.n, self.changes = ctx, 0, {}
        self.changeset = Changeset(
            label="Agent's changes", description="Files this test agent edited.", change_kind="session"
        )

    async def _propose(self, sink: TurnSink, tool: str, change: FileChange) -> bool:
        call_id = f"call-{self.n}-{tool}"
        path = change.uri.removeprefix("file://")
        args = {"file_path": path}
        await sink.tool_call_started(call_id, tool, args, display_name=f"{tool} file")
        outcome = await sink.confirm_tool_call(ToolConfirmation(
            call_id=call_id, name=tool, display_name=f"{tool} file",
            invocation_message=f"{tool} {path}", tool_input=args, edits=(change,),
        ))
        if not outcome.approved:
            return False
        first = self.changes.get(change.uri)
        self.changes[change.uri] = FileChange(
            uri=change.uri, before=first.before if first else change.before, after=change.after
        )
        await sink.tool_call_completed(
            call_id, [await sink.file_edit(change)], success=True, past_tense_message=f"{tool} {path}"
        )
        await self.ctx.publisher.changes_published(self.changeset, list(self.changes.values()))
        return True

    async def send_user_message(self, message: UserMessage, sink: TurnSink) -> None:
        self.n += 1
        edited = await self._propose(sink, "Edit", FileChange(
            uri=f"{FOLDER}/steps.py", before=_source(self.n - 1).encode(), after=_source(self.n).encode(),
        ))
        written = await self._propose(sink, "Write", FileChange(
            uri=f"{FOLDER}/notes_{self.n}.md", after=f"# Notes {self.n}\n\nWritten by the test agent.\n".encode(),
        ))
        await sink.text_delta(f"Edit {'approved' if edited else 'denied'}, write {'approved' if written else 'denied'}.")

    async def cancel(self, reason=None): pass
    async def aclose(self): pass


class P:
    @property
    def agent(self):
        return AgentInfo(provider="fakeedit", display_name="Fake Editor", description="test",
                         models=(ModelInfo(id="m", name="m"),))

    async def create_session(self, ctx: AgentSessionContext): return S(ctx)


async def main():
    async with serve_websocket(Host(P(), LoopbackSingleUserPolicy()), port=4394):
        await asyncio.Event().wait()


asyncio.run(main())
