"""Live updates over a WebSocket."""

from __future__ import annotations

import asyncio

from fastapi import APIRouter, WebSocket
from starlette.websockets import WebSocketDisconnect

from .. import __version__
from ..middleware import client_address
from .api import Api

_AUTH_TIMEOUT = 5  # Seconds a WebSocket client has to send its token.
_PING_INTERVAL = 25  # Keeps idle connections open through proxies.


async def _read_until_closed(websocket: WebSocket) -> None:
    """Reads (and ignores) client messages until the client disconnects."""
    try:
        while True:
            await websocket.receive_text()
    except (WebSocketDisconnect, RuntimeError):
        return


def routes(api: Api) -> APIRouter:
    router = APIRouter()
    access, failures = api.access, api.access.failures

    @router.websocket("/api/live")
    async def live(websocket: WebSocket):
        """Pushes a message for every change to any run.

        The first message from the client must be {"type": "auth", "token":
        "..."}: browsers can't set headers on WebSockets, and a token in the
        URL would end up in logs.
        """
        address = client_address(websocket)
        await websocket.accept()
        try:
            hello = await asyncio.wait_for(websocket.receive_json(), timeout=_AUTH_TIMEOUT)
        except Exception:
            await websocket.close(code=4401)
            return
        if not (isinstance(hello, dict) and hello.get("type") == "auth" and access.token_ok(hello.get("token"))):
            # As for requests: only wrong tokens are throttled.
            if failures.blocked(address):
                await websocket.close(code=4429)
                return
            failures.record(address)
            await websocket.send_json({"type": "error", "message": "Missing or wrong token"})
            await websocket.close(code=4401)
            return
        await websocket.send_json({"type": "ready", "version": __version__})
        generation = access.generation

        with api.broadcaster.subscribe() as queue:
            reader = asyncio.create_task(_read_until_closed(websocket))
            try:
                while not reader.done():
                    getter = asyncio.ensure_future(queue.get())
                    done, _ = await asyncio.wait(
                        {getter, reader}, timeout=_PING_INTERVAL, return_when=asyncio.FIRST_COMPLETED
                    )
                    if access.generation != generation:  # The token was rotated.
                        getter.cancel()
                        await websocket.send_json({"type": "error", "message": "The token changed"})
                        await websocket.close(code=4401)
                        return
                    if getter in done:
                        await websocket.send_json(getter.result())
                        continue
                    getter.cancel()
                    if not reader.done():
                        await websocket.send_json({"type": "ping"})
            except (WebSocketDisconnect, RuntimeError):
                pass
            finally:
                reader.cancel()

    return router
