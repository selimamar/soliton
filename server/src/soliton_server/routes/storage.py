"""Space: how much each run takes, thinning, deleting, compacting, backups."""

from __future__ import annotations

import logging
import os
import pathlib
import tempfile
import threading
from datetime import timedelta
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Query
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import StreamingResponse

from ..backup import BackupError, back_up_engine, backup_name
from ..schemas import DeleteRunsIn
from .api import Api, MaxPoints

log = logging.getLogger(__name__)


def routes(api: Api) -> APIRouter:
    router = APIRouter()
    store, engine, backup_folder = api.store, api.engine, api.backup_folder
    auth = [Depends(api.access.require_token)]

    @router.get("/api/storage", dependencies=auth)
    def storage():
        return store.storage()

    @router.post("/api/storage/thin", dependencies=auth)
    def thin_older(olderThanDays: Annotated[float, Query(ge=0, le=36_500)],
                   maxPoints: MaxPoints = 1000):
        """Thins every run that ended more than olderThanDays ago."""
        count, freed, changes = store.thin_older(timedelta(days=olderThanDays), maxPoints)
        api.publish(changes)
        return {"thinned": count, "freed": freed}

    @router.post("/api/storage/delete", dependencies=auth)
    def delete_runs(body: DeleteRunsIn):
        """Deletes the given runs at once (the app's "Delete old runs"), in
        one transaction. Live and queued runs are kept, and ids it doesn't
        know are passed over: both are counted as skipped."""
        deleted, freed, skipped, changes = store.delete_runs(body.runIds)
        api.publish(changes)
        return {"deleted": deleted, "freed": freed, "skipped": skipped}

    @router.post("/api/storage/compact", dependencies=auth)
    async def compact():
        return await run_in_threadpool(store.compact)

    # Backups (the app's "Download a backup"): the copy is made next to the
    # database, opened, then removed from the disk at once (it is read from
    # the open file), so nothing is left behind even if the download stops.
    backing_up = threading.Lock()  # One copy at a time.

    @router.get("/api/storage/backup", dependencies=auth)
    async def download_backup():
        """A consistent copy of the whole (SQLite) database, as a file."""
        if not backing_up.acquire(blocking=False):
            raise HTTPException(status_code=409, detail="A backup is already being made")
        try:
            path = await run_in_threadpool(back_up_engine, engine, backup_folder)
        except BackupError as error:
            raise HTTPException(status_code=409, detail=str(error))
        finally:
            backing_up.release()
        file = open(path, "rb")
        size = os.fstat(file.fileno()).st_size
        try:
            path.unlink()
            removed = True
        except OSError:  # Windows can't remove an open file: removed after.
            removed = False
        log.info("Sending a backup of the database (%d bytes)", size)

        def chunks():
            try:
                while chunk := file.read(1024 * 1024):
                    yield chunk
            finally:
                file.close()
                if not removed:
                    path.unlink(missing_ok=True)

        return StreamingResponse(chunks(), media_type="application/vnd.sqlite3", headers={
            "Content-Length": str(size),
            "Content-Disposition": f'attachment; filename="{backup_name()}"',
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
        })

    return router
