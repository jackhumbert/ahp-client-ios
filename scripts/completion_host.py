"""Test-only host: suggests `/` commands and `@` files for a message being typed.

The items are shaped by ahp-py's Claude Code host (its `completions.py`), for
made-up commands and files; nothing on disk is read. Like that host, a new
session answers its first request with nothing, because its agent is still
starting. Each reply lists the attachments the message arrived with. Serves
127.0.0.1:4399, so `local_gateway.py` can sit in front of it as "mac-a".
"""
import asyncio
import json

from ahp_host import Host, LoopbackSingleUserPolicy
from ahp_host.provider.base import (
    AgentInfo, AgentSessionContext, CompletionItem, CompletionRequest, ModelInfo, TurnSink, UserMessage,
)
from ahp_host.ws import serve_websocket
from ahp_host_claude.completions import TRIGGERS, slash_items, token_of

COMMANDS = [
    {"name": "compact", "description": "Summarize the conversation to free up context", "argumentHint": "[instructions]"},
    {"name": "context", "description": "Show what fills the context window"},
    {"name": "code-review", "description": "Review the current diff\nSecond line, not shown in a list", "argumentHint": "[low|high]"},
    {"name": "init", "description": "Write a CLAUDE.md for this project"},
    {"name": "design:critique", "description": "Give feedback on a design"},
    {"name": "security-review", "description": "Review pending changes for security problems"},
    {"name": "plain"},
]
FILES = [
    "README.md", "src/", "src/main.py", "src/steps.py", "src/deeply/nested/folder/with/a/long/path/to/settings.py",
    "tests/test_main.py", "notes/my plan.md",
]


def file_items(token, end: int) -> list[CompletionItem]:
    items = []
    for path in FILES:
        if token.typed.casefold() not in path.casefold():
            continue
        shown, folder = path.rstrip("/"), path.endswith("/")
        items.append(CompletionItem(
            insert_text=f'@"{shown}" ' if " " in shown else f"@{shown} ",
            range_start=token.start, range_end=end,
            attachment={
                "type": "resource", "uri": f"file:///repo/{shown}",
                "label": shown.rsplit("/", 1)[-1] + ("/" if folder else ""),
                "displayKind": "directory" if folder else "document",
                "_meta": {"test": path},
            },
        ))
    return items


class S:
    async def send_user_message(self, message: UserMessage, sink: TurnSink) -> None:
        attachments = message.raw.get("attachments") or []
        await sink.text_delta(f"```json\n{json.dumps(attachments, indent=1, sort_keys=True)}\n```")

    async def cancel(self, reason=None): pass
    async def aclose(self): pass


class P:
    completion_trigger_characters = TRIGGERS

    def __init__(self): self.started = set()

    @property
    def agent(self):
        return AgentInfo(provider="fakecomplete", display_name="Fake Completer", description="test",
                         models=(ModelInfo(id="m", name="m"),))

    async def create_session(self, ctx: AgentSessionContext): return S()

    async def complete(self, request: CompletionRequest):
        if request.chat not in self.started:
            self.started.add(request.chat)
            return ()
        token = token_of(request)
        if token is None:
            return ()
        if token.trigger == "/":
            return slash_items(token, request.offset, COMMANDS)
        return file_items(token, request.offset)


async def main():
    async with serve_websocket(Host(P(), LoopbackSingleUserPolicy()), port=4399):
        await asyncio.Event().wait()


asyncio.run(main())
