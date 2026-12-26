"""The server itself: whether it is up, and its main and job tokens."""

from __future__ import annotations

from typing import Optional

from fastapi import APIRouter, Depends
from fastapi.responses import Response

from .. import __version__
from ..auth import Authorization
from ..schemas import RotateTokenIn
from .api import Api


def routes(api: Api) -> APIRouter:
    router = APIRouter()
    access = api.access
    auth = [Depends(access.require_token)]

    @router.get("/api/health")
    def health():
        """Public: for uptime checks."""
        return {"status": "ok", "version": __version__}

    @router.get("/api/session", dependencies=auth)
    def session():
        """Checks a token (the app's "Connect" button), and says whether a
        job token is set."""
        return {"ok": True, "version": __version__, "jobToken": access.has_job_token}

    @router.post("/api/token/rotate", dependencies=auth)
    def rotate_token(body: Optional[RotateTokenIn] = None, authorization: Authorization = None):
        """A new main token, shown this once; the current one stops working,
        and live connections made with it are closed. With revokeOthers,
        every agent token and the job token stop working too: whoever had
        the old main token could have made their own."""
        token, revoked = access.rotate(authorization, body is not None and body.revokeOthers)
        if revoked["agentTokens"]:
            api.agents_changed("tokens")
        api.broadcast({"type": "ping"})  # Wakes live connections, to close old ones.
        return {"token": token, "revoked": revoked}

    @router.post("/api/job-token", dependencies=auth)
    def create_job_token(authorization: Authorization = None):
        """A new job token, replacing any earlier one: shown this once."""
        return {"token": access.new_job_token(authorization)}

    @router.delete("/api/job-token", dependencies=auth)
    def delete_job_token(authorization: Authorization = None):
        """Jobs need the main token again."""
        access.delete_job_token(authorization)
        return Response(status_code=204)

    return router
