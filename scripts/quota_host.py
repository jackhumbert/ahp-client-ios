"""Test-only host: the echo agent with account quota, on 127.0.0.1:4395.

Two sources: "echo", whose made-up limits cover a percentage, a count, a
status with no number, a limit already reached and one the account lacks; and "silent", which always
fails, as Claude's does until a session has run. It is how the app's Usage
screen is exercised.

Run it with the sibling checkout's venv:

    ../ahp-py/.venv/bin/python scripts/quota_host.py [--port 4395]
"""

import argparse
import asyncio
from datetime import UTC, datetime, timedelta
from typing import Any

from ahp_host import Host, LoopbackSingleUserPolicy
from ahp_host.provider import EchoProvider
from ahp_host.ws import serve_websocket


def after(**delta: float) -> str:
    return (datetime.now(UTC) + timedelta(**delta)).isoformat()


class Plan:
    async def read_quota(self) -> dict[str, Any]:
        seen = {"_meta": {"ahp-py/observedAt": after(minutes=-12)}}
        plan = [
            {"meterId": "five_hour", "window": "PT5H", "usedPercent": 42.0, "status": "ok", "resetsAt": after(hours=2), **seen},
            {"meterId": "seven_day", "window": "P7D", "usedPercent": 91.0, "status": "warning", "resetsAt": after(days=3), **seen},
            {"meterId": "seven_day_opus", "window": "P7D", "status": "ok", "resetsAt": after(days=3), **seen},
        ]
        requests = {"meterId": "premium", "label": "premium requests", "used": 300, "limit": 300, "unit": "requests"}
        why = {"ahp-py/statusReason": "Not turned on for this account"}
        off = {"meterId": "overage", "status": "unavailable", "_meta": why}
        return {
            "pools": [
                {"poolId": "plan", "label": "Plan", "meters": plan},
                {"poolId": "extra", "label": "Extra", "meters": [requests]},
                {"poolId": "overage", "label": "Extra usage", "meters": [off]},
            ]
        }


class Silent:
    async def read_quota(self) -> dict[str, Any]:
        raise RuntimeError("nothing observed yet")


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=4395)
    port = parser.parse_args().port
    host = Host(
        EchoProvider(delay=0.02),
        LoopbackSingleUserPolicy(),
        quota_sources={"echo": Plan(), "silent": Silent()},
    )
    async with serve_websocket(host, bind="127.0.0.1", port=port) as server:
        print(f"quota host listening on {server.url}", flush=True)
        await asyncio.Event().wait()


asyncio.run(main())
