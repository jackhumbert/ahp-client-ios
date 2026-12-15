"""Test-only host: the echo agent with automations, on 127.0.0.1:4399.

Advertises `InitializeResult.automations` (create, schedules, one-time
triggers, both run targets, validation), keeps automations in memory, and
answers each run with an echo. It is how the app's Automations screen and
"Send Later…" are exercised; nothing here persists across a restart.

Run it with the sibling checkout's venv:

    ../ahp-py/.venv/bin/python scripts/automation_host.py
"""
import asyncio

from ahp_host import Host, LoopbackSingleUserPolicy
from ahp_host.core.automations import InMemoryAutomationStore
from ahp_host.provider import EchoProvider
from ahp_host.ws import serve_websocket


async def main() -> None:
    host = Host(
        EchoProvider(delay=0.02, capabilities={"multipleChats": {"fork": True}}),
        LoopbackSingleUserPolicy(),
        automations=InMemoryAutomationStore(),
    )
    async with serve_websocket(host, bind="127.0.0.1", port=4399) as server:
        print(f"automation host listening on {server.url}", flush=True)
        await asyncio.Event().wait()


asyncio.run(main())
