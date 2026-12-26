"""What every request passes through first: compression, and a limit on how
much of a request's body is read."""

from __future__ import annotations

from typing import Callable, Optional

from fastapi import HTTPException
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import JSONResponse
from starlette.middleware.gzip import GZipMiddleware
from starlette.requests import HTTPConnection


def client_address(connection) -> str:
    client = getattr(connection, "client", None)
    return client.host if client is not None else "?"


class Compress(GZipMiddleware):
    """Gzip for answers the client accepts compressed, except backup
    downloads: a database file streams as it is, with its length."""

    async def __call__(self, scope, receive, send) -> None:
        if scope["type"] == "http" and scope["path"] == "/api/storage/backup":
            await self.app(scope, receive, send)
        else:
            await super().__call__(scope, receive, send)


STRANGER_BYTES = 64 * 1024  # The largest body read before its token is checked.


class BodyLimit:
    """Refuses request bodies over [max_bytes] with 413: at once when the
    client gives their size (Content-Length), else as soon as more arrives.

    A body is read, and parsed, before an endpoint looks at the token. So one
    over STRANGER_BYTES is refused first if [stranger] (the client's address
    and its Authorization header) says so: strangers can't fill the memory."""

    def __init__(self, app, max_bytes: int,
                 stranger: Callable[[str, str], Optional[HTTPException]]) -> None:
        self.app, self.max_bytes, self.stranger = app, max_bytes, stranger

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        headers = dict(scope.get("headers") or [])
        length = headers.get(b"content-length")
        limit, refusal = self.max_bytes, HTTPException(413, "Request too large")
        if length is None:
            large = b"transfer-encoding" in headers  # It may be.
        else:
            large = not length.isdigit() or int(length) > STRANGER_BYTES
        if large:
            stranger = await run_in_threadpool(
                self.stranger, client_address(HTTPConnection(scope)),
                headers.get(b"authorization", b"").decode("latin-1"))
            if stranger is not None:
                limit, refusal = min(limit, STRANGER_BYTES), stranger
        refused = JSONResponse(status_code=refusal.status_code,
                               content={"detail": refusal.detail}, headers=refusal.headers)
        if length is not None and (not length.isdigit() or int(length) > limit):
            return await refused(scope, receive, send)
        received = 0
        exceeded = started = False

        async def limited_receive():
            nonlocal received, exceeded
            message = await receive()
            if message["type"] == "http.request":
                received += len(message.get("body", b""))
                if received > limit:
                    exceeded = True
                    raise _TooLarge()
            return message

        async def tracking_send(message):
            nonlocal started
            if exceeded:  # FastAPI answers 400 for a body it couldn't read: ours instead.
                return
            if message["type"] == "http.response.start":
                started = True
            await send(message)

        try:
            await self.app(scope, limited_receive, tracking_send)
        except _TooLarge:
            pass
        if exceeded and not started:
            await refused(scope, receive, send)


class _TooLarge(Exception):
    pass
