"""The HTTP and WebSocket API, put together. See server/README.md for the
endpoints; they are in routes/, who may use them in auth.py."""

from __future__ import annotations

import asyncio
import logging
import pathlib
import tempfile
from collections.abc import Callable
from contextlib import asynccontextmanager
from datetime import datetime, timedelta
from typing import Optional

from fastapi import FastAPI
from fastapi.concurrency import run_in_threadpool
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from sqlalchemy.exc import DataError

from . import __version__
from .agents import AgentStore
from .auth import Access
from .backup import remove_stale, sqlite_file
from .config import Settings, check_token
from .db import make_engine, make_sessionmaker
from .live import Broadcaster
from .middleware import BodyLimit, Compress
from .notify import NtfyNotifier
from .routes import Api, add_routes
from .store import (
    RUN_KEY_REFUSED,
    CardNotFound,
    Change,
    DatasetNotFound,
    FieldNotFound,
    ImageNotFound,
    NumberTooLarge,
    RunKeyRefused,
    RunNotFound,
    Store,
    SuggestionNotFound,
    utcnow,
)

log = logging.getLogger(__name__)

# A page served from this computer (Settings.cors_local).
LOCAL_ORIGIN = r"http://(localhost|127\.0\.0\.1|\[::1\])(:\d+)?"
THIN_CHECK = timedelta(hours=1)  # How often automatic thinning looks for old runs.
# A logger that can't reach the server tries again at least once a minute.
LOGGERS_RETURN = timedelta(minutes=3)


class Absence:
    """Whether the server itself was away (just started, or its computer was
    asleep) a moment ago: then no run was heard from, and their loggers get
    LOGGERS_RETURN to come back before any is marked as lost."""

    def __init__(self, now: datetime, between_checks: timedelta) -> None:
        self._gap = 3 * between_checks + timedelta(minutes=1)
        self._last, self._back = now, now

    def over(self, now: datetime) -> bool:
        """Ask at every check."""
        if now - self._last > self._gap:
            self._back = now
        self._last = now
        return now - self._back >= LOGGERS_RETURN


def create_app(
    settings: Optional[Settings] = None,
    *,
    notifier: Optional[Callable[[Change], None]] = None,
    clock: Callable[[], datetime] = utcnow,
    stale_check_seconds: float = 30,
) -> FastAPI:
    settings = settings or Settings.from_env()
    check_token(settings.token)
    engine = make_engine(settings.database_url)
    sessions = make_sessionmaker(engine)
    store = Store(sessions, clock)
    agents = AgentStore(sessions, clock)
    if notifier is None and settings.ntfy_url:
        notifier = NtfyNotifier(settings.ntfy_url, settings.ntfy_token, settings.notify_on,
                                details=settings.ntfy_details)
    database_file = sqlite_file(settings.database_url)
    api = Api(
        store=store, agents=agents, access=Access(store, agents, settings),
        broadcaster=Broadcaster(), engine=engine, notifier=notifier,
        backup_folder=database_file.parent if database_file else pathlib.Path(tempfile.gettempdir()),
    )

    next_thin = [clock()]  # Automatic thinning (SOLITON_THIN_AFTER_DAYS), hourly.

    async def check_stale_runs() -> None:
        absence = Absence(clock(), timedelta(seconds=stale_check_seconds))
        while True:
            await asyncio.sleep(stale_check_seconds)
            try:
                if absence.over(clock()):
                    api.publish(await run_in_threadpool(store.mark_stale, settings.stale_after))
                api.publish(await run_in_threadpool(store.warn_time_limits))
                if settings.thin_after is not None and clock() >= next_thin[0]:
                    next_thin[0] = clock() + THIN_CHECK
                    _, _, changes = await run_in_threadpool(store.thin_older, settings.thin_after)
                    api.publish(changes)
            except Exception:
                log.exception("Checking for stale runs failed")

    @asynccontextmanager
    async def lifespan(_: FastAPI):
        api.broadcaster.bind(asyncio.get_running_loop())
        if database_file is not None:
            remove_stale(api.backup_folder)
        task = asyncio.create_task(check_stale_runs()) if stale_check_seconds > 0 else None
        yield
        if task is not None:
            task.cancel()
        engine.dispose()

    app = FastAPI(title="Soliton server", version=__version__, lifespan=lifespan)
    app.state.store = store
    app.state.agents = agents
    app.state.settings = settings
    app.add_middleware(
        CORSMiddleware,
        allow_origins=list(settings.cors_origins),
        allow_origin_regex=LOCAL_ORIGIN if settings.cors_local else None,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    app.add_middleware(BodyLimit, max_bytes=settings.max_body_bytes,
                       stranger=api.access.stranger)
    # Compressed answers for clients that accept them (the app, browsers):
    # the runs list is several MB of JSON, a tenth of that compressed.
    app.add_middleware(Compress, minimum_size=1024, compresslevel=6)

    _add_error_answers(app)
    add_routes(app, api)
    return app


def _add_error_answers(app: FastAPI) -> None:
    """What each of the store's errors is over HTTP."""

    @app.exception_handler(RunNotFound)
    async def run_not_found(_, error: RunNotFound):
        return JSONResponse(status_code=404, content={"detail": f"No run with id '{error.args[0]}'"})

    @app.exception_handler(RunKeyRefused)
    async def run_key_refused(_, error: RunKeyRefused):
        return JSONResponse(status_code=403, content={"detail": RUN_KEY_REFUSED})

    @app.exception_handler(NumberTooLarge)
    async def number_too_large(_, error: NumberTooLarge):
        return JSONResponse(status_code=422, content={"detail": str(error)})

    @app.exception_handler(DataError)
    @app.exception_handler(OverflowError)
    async def not_storable(_, error: Exception):
        # Refused for good (422): on a 500, a logger sends it again for ever.
        log.warning("The database refused a value: %s", error)
        return JSONResponse(status_code=422,
                            content={"detail": "The database can't store one of the values"})

    @app.exception_handler(DatasetNotFound)
    async def dataset_not_found(_, error: DatasetNotFound):
        return JSONResponse(status_code=404,
                            content={"detail": f"No dataset with id '{error.args[0]}'"})

    @app.exception_handler(ImageNotFound)
    async def image_not_found(_, error: ImageNotFound):
        return JSONResponse(status_code=404, content={"detail": f"No image '{error.args[0]}'"})

    @app.exception_handler(FieldNotFound)
    async def field_not_found(_, error: FieldNotFound):
        return JSONResponse(status_code=404, content={"detail": f"No field '{error.args[0]}'"})

    @app.exception_handler(CardNotFound)
    async def card_not_found(_, error: CardNotFound):
        return JSONResponse(status_code=404, content={"detail": f"No card '{error.args[0]}'"})

    @app.exception_handler(SuggestionNotFound)
    async def suggestion_not_found(_, error: SuggestionNotFound):
        return JSONResponse(status_code=404,
                            content={"detail": f"No suggestion '{error.args[0]}'"})
