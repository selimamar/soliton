"""The HTTP and WebSocket API. See server/README.md for the endpoints."""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import json
import os
import pathlib
import secrets
import logging
import tempfile
import threading
import time
from collections import deque
from collections.abc import Callable, Iterable, Iterator
from contextlib import asynccontextmanager, contextmanager
from datetime import datetime, timedelta
from typing import Annotated, Literal, Optional

from fastapi import Depends, FastAPI, Header, HTTPException, Path, Query, Request, WebSocket
from fastapi.concurrency import run_in_threadpool
from fastapi.middleware.cors import CORSMiddleware
from starlette.middleware.gzip import GZipMiddleware
from fastapi.responses import JSONResponse, Response, StreamingResponse
from sqlalchemy.exc import DataError
from starlette.requests import HTTPConnection
from starlette.websockets import WebSocketDisconnect

from . import __version__
from .backup import BackupError, back_up_engine, backup_name, remove_stale, sqlite_file
from .agents import Agent, AgentStore, normalize_provider
from .config import Settings, check_token, replace_private
from .db import make_engine, make_sessionmaker
from .live import Broadcaster
from .notify import NtfyNotifier
from .schemas import (
    RUN_ID_PATTERN,
    AgentNoteIn,
    AgentTokenIn,
    BoardCardIn,
    BoardCardPatch,
    DatasetIn,
    DeleteRunsIn,
    EventsIn,
    RunIn,
    RunNotesIn,
    RotateTokenIn,
    SimilarIn,
    SuggestionIn,
    SuggestionUpdate,
)
from .store import (
    CardNotFound,
    Change,
    DatasetNotFound,
    FieldNotFound,
    ImageNotFound,
    NumberTooLarge,
    RUN_KEY_REFUSED,
    RunKeyRefused,
    RunNotFound,
    RunNotEnded,
    RunNotLive,
    Store,
    SuggestionNotFound,
    utcnow,
)

log = logging.getLogger(__name__)

RunId = Annotated[str, Path(pattern=RUN_ID_PATTERN)]
# A page served from this computer (Settings.cors_local).
LOCAL_ORIGIN = r"http://(localhost|127\.0\.0\.1|\[::1\])(:\d+)?"
MaxPoints = Annotated[int, Query(ge=4, le=20_000)]
THIN_CHECK = timedelta(hours=1)  # How often automatic thinning looks for old runs.
# Full-resolution reads (`soliton.runs()`), a page at a time.
PageSize = Annotated[int, Query(ge=1, le=50_000)]
# The key a logger made for its run (see Store._check_writer).
RunKey = Annotated[Optional[str], Header(alias="X-Run-Key", max_length=200)]
Authorization = Annotated[Optional[str], Header()]

JOB_TOKEN_KEY = "jobTokenHash"
MAIN_TOKEN_KEY = "mainTokenHash"
RETIRED_TOKENS_KEY = "retiredTokenHashes"
JOB_TOKEN_REFUSED = (
    "This is the job token: it can only add and update runs and data. "
    "Use the server's main token here."
)
AGENT_TOKEN_REFUSED = (
    "This is an agent token: it can read runs, data and the board, and (with "
    "agent access) write notes, update board cards and suggest runs, but not "
    "this. Ask the person to do it in the app."
)
READ_ONLY_REFUSED = (
    "This agent token can only read. Ask the person for one with agent access "
    "(the app's Settings → Agents) to write notes, update cards or suggest runs."
)
AgentId = Annotated[str, Path(pattern=r"^[A-Za-z0-9_-]{1,32}$")]
# Who an agent using the main token says it is (for the activity list).
AgentHeader = Annotated[Optional[str], Header(max_length=200)]

_AUTH_TIMEOUT = 5  # Seconds a WebSocket client has to send its token.

# Wrong tokens allowed from one address per window; past that, wrong tokens
# from it get 429 until the window has passed. A right token still gets in:
# many clients can share one address (a cluster's NAT, a host's router), and
# one job still holding a rotated-away token mustn't lock out all the rest.
# Guessing stays hopeless: tokens the server makes have 256 bits, and one
# set by hand needs at least 16 characters.
AUTH_FAILURES_ALLOWED = 20
AUTH_FAILURE_WINDOW = 60.0


class AuthFailures:
    """Wrong tokens per client address, over the last [window] seconds."""

    def __init__(self, allowed: int = AUTH_FAILURES_ALLOWED, window: float = AUTH_FAILURE_WINDOW,
                 clock: Callable[[], float] = time.monotonic) -> None:
        self._allowed, self._window, self._clock = allowed, window, clock
        self._failures: dict[str, deque[float]] = {}
        self._lock = threading.Lock()

    def _recent(self, address: str, now: float) -> deque[float]:
        times = self._failures.get(address)
        if times is None:
            return deque()
        while times and times[0] <= now - self._window:
            times.popleft()
        if not times:
            del self._failures[address]
        return times

    def blocked(self, address: str) -> bool:
        with self._lock:
            return len(self._recent(address, self._clock())) >= self._allowed

    def record(self, address: str) -> None:
        with self._lock:
            now = self._clock()
            times = self._recent(address, now)
            if address not in self._failures:
                if len(self._failures) > 10_000:  # Many addresses: forget the oldest.
                    self._failures.pop(next(iter(self._failures)))
                self._failures[address] = times
            times.append(now)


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


# A logger that can't reach the server tries again at least once a minute.
LOGGERS_RETURN = timedelta(minutes=3)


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
                self.stranger, _client_address(HTTPConnection(scope)),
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


def _plain(content: object) -> JSONResponse:
    """[content] as JSON, for the answers that can be large. The Store's are
    dicts, lists, strings and numbers already; FastAPI would walk through all
    of them first to convert anything else, which takes longer than the rest."""
    return JSONResponse(content)


def _job_reply(run: dict) -> dict:
    """What the job token gets back for a run it wrote: not what's in it
    (tags and notes written in the app, or carried over from a queued job
    it took the place of). The logger reads nothing more."""
    return {"id": run["id"], "status": run["status"]}


def _queued_for_job(run: dict) -> dict:
    """A queued run as the job token lists it (`soliton queue`)."""
    system = run.get("system") or {}
    return {
        "id": run["id"],
        "status": run["status"],
        "name": run.get("name"),
        "project": run.get("project"),
        "host": run.get("host"),
        "startedAt": run.get("startedAt"),
        "system": {key: system[key] for key in ("slurm", "agent") if key in system},
    }


def _client_address(connection) -> str:
    client = getattr(connection, "client", None)
    return client.host if client is not None else "?"
_PING_INTERVAL = 25  # Keeps idle connections open through proxies.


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
    broadcaster = Broadcaster()
    if notifier is None and settings.ntfy_url:
        notifier = NtfyNotifier(settings.ntfy_url, settings.ntfy_token, settings.notify_on,
                                details=settings.ntfy_details)

    def publish(changes: Iterable[Change]) -> None:
        for change in changes:
            broadcaster.publish(change.to_json())
            if notifier is not None:
                try:
                    notifier(change)
                except Exception:
                    log.exception("Notification failed")

    next_thin = [clock()]  # Automatic thinning (SOLITON_THIN_AFTER_DAYS), hourly.

    async def check_stale_runs() -> None:
        absence = Absence(clock(), timedelta(seconds=stale_check_seconds))
        while True:
            await asyncio.sleep(stale_check_seconds)
            try:
                if absence.over(clock()):
                    publish(await run_in_threadpool(store.mark_stale, settings.stale_after))
                publish(await run_in_threadpool(store.warn_time_limits))
                if settings.thin_after is not None and clock() >= next_thin[0]:
                    next_thin[0] = clock() + THIN_CHECK
                    _, _, changes = await run_in_threadpool(store.thin_older, settings.thin_after)
                    publish(changes)
            except Exception:
                log.exception("Checking for stale runs failed")

    database_file = sqlite_file(settings.database_url)
    backup_folder = database_file.parent if database_file else pathlib.Path(tempfile.gettempdir())

    @asynccontextmanager
    async def lifespan(_: FastAPI):
        broadcaster.bind(asyncio.get_running_loop())
        if database_file is not None:
            remove_stale(backup_folder)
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
                       stranger=lambda *who: stranger(*who))
    # Compressed answers for clients that accept them (the app, browsers):
    # the runs list is several MB of JSON, a tenth of that compressed.
    app.add_middleware(Compress, minimum_size=1024, compresslevel=6)

    failures = AuthFailures()

    # The main token: the configured one (SOLITON_TOKEN or the token file),
    # unless it was rotated from the app since. Only hashes are kept: the
    # current one, and every token rotated away (never accepted again, even
    # if a config still holds it). A configured token that is neither is one
    # the admin set on purpose, and replaces a rotated one.
    retired = set(json.loads(store.setting(RETIRED_TOKENS_KEY) or "[]"))
    rotated, configured = store.setting(MAIN_TOKEN_KEY), _token_hash(settings.token)
    if rotated is not None and rotated != configured and configured not in retired:
        store.set_setting(MAIN_TOKEN_KEY, None)
        rotated = None
    elif rotated is not None and rotated != configured:
        log.warning("The main token was rotated from the app; the configured one is no "
                    "longer accepted (update SOLITON_TOKEN or the token file).")
    main_token = {"hash": rotated or configured, "generation": 0}

    def token_ok(candidate: object) -> bool:
        # Never an empty token: it is what a request without one sends.
        return isinstance(candidate, str) and bool(candidate) and hmac.compare_digest(
            _token_hash(candidate), main_token["hash"]
        )

    # Held while tokens are made or revoked: one made with the old main token
    # as it is rotated away would outlive it.
    token_lock = threading.Lock()

    @contextmanager
    def changing_tokens(authorization: Optional[str]) -> Iterator[None]:
        """Checks again, now that no rotation is under way, that the request
        has the current main token."""
        with token_lock:
            if not token_ok(bearer(authorization)):
                raise unauthorized()
            yield

    # The optional job token (the app's Settings → Advanced security): for
    # jobs on clusters, it can do what a logger does (create and update
    # runs, send their events, describe datasets) and list queued jobs
    # (`soliton queue`): not read what was logged, change tags and notes,
    # delete anything or follow live updates. A run that exists it can only
    # change with that run's key (X-Run-Key), which the logger that started
    # it made (Store._check_writer). Only its hash is kept.
    job_token = {"hash": store.setting(JOB_TOKEN_KEY)}

    def is_job_token(candidate: str) -> bool:
        expected = job_token["hash"]
        return bool(candidate) and expected is not None and hmac.compare_digest(
            _token_hash(candidate), expected
        )

    def bearer(authorization: Optional[str]) -> str:
        scheme, _, token = (authorization or "").partition(" ")
        return token.strip() if scheme.lower() == "bearer" else ""

    def unauthorized() -> HTTPException:
        return HTTPException(status_code=401, detail="Missing or wrong token",
                             headers={"WWW-Authenticate": "Bearer"})

    def throttled(address: str) -> Optional[HTTPException]:
        if not failures.blocked(address):
            return None
        return HTTPException(status_code=429, detail="Too many wrong tokens; try again in a minute",
                             headers={"Retry-After": str(int(AUTH_FAILURE_WINDOW))})

    def refuse(address: str, token: str) -> HTTPException:
        if token:  # No token at all isn't a guess (e.g. a first visit).
            failures.record(address)
        return unauthorized()

    def stranger(address: str, authorization: str) -> Optional[HTTPException]:
        """What to answer an Authorization header without any token the
        server takes; None if it has one. Counts wrong ones as [identify]."""
        token = bearer(authorization)
        if token and (token_ok(token) or is_job_token(token)
                      or agents.agent_for(token) is not None):
            return None
        return throttled(address) or refuse(address, token)

    def identify(request: Request, authorization: Optional[str]) -> Agent:
        """Who the token is: the main token ("main"; an agent using it may
        say who it is in X-Soliton-Agent headers), the job token ("job") or
        an agent token ("read" or "agent"). 401 for any other."""
        address = _client_address(request)
        token = bearer(authorization)
        if token_ok(token):
            headers = request.headers
            return Agent(
                access="main",
                name=(headers.get("x-soliton-agent-name") or "")[:100],
                provider=normalize_provider(headers.get("x-soliton-agent")),
                project=(headers.get("x-soliton-agent-project") or "")[:200],
            )
        if token and is_job_token(token):
            return Agent(access="job")
        agent = agents.agent_for(token) if token else None
        if agent is not None:
            return agent
        raise throttled(address) or refuse(address, token)

    def require_token(request: Request,
                      authorization: Annotated[Optional[str], Header()] = None) -> Agent:
        """The server's main token (the app's)."""
        who = identify(request, authorization)
        if who.access == "job":
            raise HTTPException(status_code=403, detail=JOB_TOKEN_REFUSED)
        if who.access != "main":
            raise HTTPException(status_code=403, detail=AGENT_TOKEN_REFUSED)
        return who

    def require_writer(request: Request,
                       authorization: Annotated[Optional[str], Header()] = None) -> str:
        """The main token or the job token: "main" or "job"."""
        who = identify(request, authorization)
        if who.access in ("read", "agent"):
            raise HTTPException(status_code=403, detail=AGENT_TOKEN_REFUSED)
        return who.access

    def require_reader(request: Request,
                       authorization: Annotated[Optional[str], Header()] = None) -> Agent:
        """The main token or an agent token: what reads runs, data and the
        board."""
        who = identify(request, authorization)
        if who.access == "job":
            raise HTTPException(status_code=403, detail=JOB_TOKEN_REFUSED)
        return who

    def require_agent(request: Request,
                      authorization: Annotated[Optional[str], Header()] = None) -> Agent:
        """The main token or an agent token with agent access: what writes
        agent notes, updates board cards and suggests runs."""
        who = require_reader(request, authorization)
        if who.access == "read":
            raise HTTPException(status_code=403, detail=READ_ONLY_REFUSED)
        return who

    auth = [Depends(require_token)]
    writers = [Depends(require_writer)]
    readers = [Depends(require_reader)]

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

    @app.get("/api/health")
    def health():
        """Public: for uptime checks."""
        return {"status": "ok", "version": __version__}

    @app.exception_handler(CardNotFound)
    async def card_not_found(_, error: CardNotFound):
        return JSONResponse(status_code=404, content={"detail": f"No card '{error.args[0]}'"})

    @app.exception_handler(SuggestionNotFound)
    async def suggestion_not_found(_, error: SuggestionNotFound):
        return JSONResponse(status_code=404,
                            content={"detail": f"No suggestion '{error.args[0]}'"})

    @app.get("/api/session", dependencies=auth)
    def session():
        """Checks a token (the app's "Connect" button), and says whether a
        job token is set."""
        return {"ok": True, "version": __version__, "jobToken": job_token["hash"] is not None}

    # Agents (see agents.py) ------------------------------------------------

    def agents_changed(event: str) -> None:
        """The app's agent views (activity, tokens, suggestions) reload."""
        broadcaster.publish({"type": "agent", "event": event})

    @app.get("/api/agent-tokens", dependencies=auth)
    def list_agent_tokens():
        return agents.list_tokens()

    @app.post("/api/agent-tokens", dependencies=auth)
    def create_agent_token(body: AgentTokenIn, authorization: Authorization = None):
        """A new agent token, shown this once."""
        with changing_tokens(authorization):
            token = agents.create_token(body)
        agents_changed("tokens")
        return token

    @app.delete("/api/agent-tokens/{token_id}", dependencies=auth)
    def delete_agent_token(token_id: AgentId):
        if not agents.delete_token(token_id):
            raise HTTPException(status_code=404, detail=f"No agent token '{token_id}'")
        agents_changed("tokens")
        return Response(status_code=204)

    @app.get("/api/agents/me")
    def whoami(who: Agent = Depends(require_reader)):
        """Who this token is and what it may do (`soliton mcp` asks first)."""
        return {**who.to_json(), "version": __version__}

    @app.get("/api/agent-activity", dependencies=readers)
    def agent_activity(limit: Annotated[int, Query(ge=1, le=1000)] = 100,
                       tokenId: Annotated[Optional[str], Query(max_length=32)] = None,
                       project: Annotated[Optional[str], Query(max_length=200)] = None):
        """What agents did, newest first."""
        return agents.activity(limit, tokenId, project)

    @app.post("/api/runs/{run_id}/agent-notes")
    def add_agent_note(run_id: RunId, body: AgentNoteIn, who: Agent = Depends(require_agent)):
        """A note from an agent on a run (the person's own note stays)."""
        note = agents.add_note(run_id, body, who)
        run = store.get_run(run_id)
        broadcaster.publish(Change(run_id=run_id, name=run["name"], event="updated",
                                   status=run["status"], notify=False).to_json())
        agents_changed("activity")
        return note

    @app.get("/api/runs/{run_id}/bundle", dependencies=readers)
    def run_bundle(run_id: RunId):
        """Everything about how a run is doing or how it ended, in one answer
        (for agents debugging it)."""
        return agents.bundle(run_id, store)

    @app.get("/api/runs/{run_id}/checks", dependencies=readers)
    def run_checks(run_id: RunId):
        """What the run's monitoring is missing, with what to do."""
        return agents.checks(run_id)

    @app.get("/api/runs/{run_id}/similar", dependencies=readers)
    def similar_to_run(run_id: RunId, limit: Annotated[int, Query(ge=1, le=50)] = 5,
                       sameProject: bool = True):
        """The runs with the closest settings to this one's."""
        run = store.get_run(run_id)
        return agents.similar(run["hyperparameters"], run["project"] if sameProject else None,
                              limit, exclude=run_id)

    @app.post("/api/similar", dependencies=readers)
    def similar_runs(body: SimilarIn):
        """The runs with the closest settings to [config]: before launching,
        whether it (or nearly) was tried already."""
        return agents.similar(body.config, body.project, body.limit)

    @app.get("/api/suggestions", dependencies=readers)
    def list_suggestions(project: Annotated[Optional[str], Query(max_length=200)] = None,
                         status: Literal["open", "accepted", "dismissed", "all"] = "open"):
        return agents.suggestions(project, None if status == "all" else status)

    @app.post("/api/suggestions")
    def suggest_run(body: SuggestionIn, who: Agent = Depends(require_agent)):
        """An agent suggests a run to try next (shown in the app's family
        tree until the person answers)."""
        suggestion = agents.suggest(body, who)
        agents_changed("suggestions")
        agents_changed("activity")
        return suggestion

    @app.patch("/api/suggestions/{suggestion_id}", dependencies=auth)
    def answer_suggestion(suggestion_id: AgentId, body: SuggestionUpdate):
        """The person sends a suggestion to an agent (a card in To do,
        assigned to it) or dismisses it."""
        suggestion, card = agents.answer_suggestion(suggestion_id, body.status, body.assignee)
        agents_changed("suggestions")
        if card is not None:
            card_changed(card["id"], "updated")
        return {"suggestion": suggestion, "card": card}

    @app.post("/api/token/rotate", dependencies=auth)
    def rotate_token(body: Optional[RotateTokenIn] = None, authorization: Authorization = None):
        """A new main token, shown this once; the current one stops working,
        and live connections made with it are closed. With revokeOthers,
        every agent token and the job token stop working too: whoever had
        the old main token could have made their own."""
        revoked = {"agentTokens": 0, "jobToken": False}
        token = secrets.token_urlsafe(32)
        with changing_tokens(authorization):
            retired.add(main_token["hash"])
            store.set_setting(RETIRED_TOKENS_KEY, json.dumps(sorted(retired)))
            store.set_setting(MAIN_TOKEN_KEY, _token_hash(token))
            main_token["hash"] = _token_hash(token)
            main_token["generation"] += 1
            if body is not None and body.revokeOthers:
                revoked["agentTokens"] = agents.delete_all_tokens()
                revoked["jobToken"] = job_token["hash"] is not None
                store.set_setting(JOB_TOKEN_KEY, None)
                job_token["hash"] = None
            if settings.token_file is not None and settings.token_file.exists():
                replace_private(settings.token_file, token + "\n")
        if revoked["agentTokens"]:
            agents_changed("tokens")
        broadcaster.publish({"type": "ping"})  # Wakes live connections, to close old ones.
        return {"token": token, "revoked": revoked}

    @app.post("/api/job-token", dependencies=auth)
    def create_job_token(authorization: Authorization = None):
        """A new job token, replacing any earlier one: shown this once."""
        token = secrets.token_urlsafe(32)
        with changing_tokens(authorization):
            store.set_setting(JOB_TOKEN_KEY, _token_hash(token))
            job_token["hash"] = _token_hash(token)
        return {"token": token}

    @app.delete("/api/job-token", dependencies=auth)
    def delete_job_token(authorization: Authorization = None):
        """Jobs need the main token again."""
        with changing_tokens(authorization):
            store.set_setting(JOB_TOKEN_KEY, None)
            job_token["hash"] = None
        return Response(status_code=204)

    @app.get("/api/runs")
    def list_runs(
        request: Request,
        status: Optional[Literal["queued", "live", "finished", "crashed"]] = None,
        authorization: Annotated[Optional[str], Header()] = None,
    ):
        """Every run, newest first. The job token: queued jobs only
        (`soliton queue`); agent tokens: all."""
        who = identify(request, authorization)
        if who.access == "job" and status != "queued":
            raise HTTPException(status_code=403, detail=JOB_TOKEN_REFUSED)
        runs = store.list_runs(status)
        if who.access == "job":
            # Only what `soliton queue` needs: which Slurm job each is.
            # Notes, tags, settings and the rest stay unread.
            return [_queued_for_job(run) for run in runs]
        return _plain(runs)

    @app.get("/api/runs/{run_id}", dependencies=readers)
    def get_run(run_id: RunId):
        return _plain(store.get_run(run_id))

    @app.put("/api/runs/{run_id}")
    def put_run(run_id: RunId, body: RunIn, role: str = Depends(require_writer),
                x_run_key: RunKey = None):
        """With the job token, an existing run only with its key (X-Run-Key)."""
        run, changes = store.put_run(run_id, body, role, x_run_key)
        publish(changes)
        reply = run if role != "job" else _job_reply(run)
        if changes and changes[0].event == "created" and not body.queued:
            agents.run_started(run)
            if (run.get("system") or {}).get("agent"):
                agents_changed("activity")
        if any(change.event == "deleted" for change in changes):
            # The run took the place of its queued job, whose board links
            # now point at it: have the app reload the board.
            broadcaster.publish({"type": "board", "event": "updated"})
        return reply

    @app.patch("/api/runs/{run_id}", dependencies=auth)
    def update_run_notes(run_id: RunId, body: RunNotesIn):
        """Tags and notes, edited in the app."""
        run, change = store.update_notes(run_id, body)
        publish([change])
        return run

    @app.post("/api/runs/{run_id}/stop", dependencies=auth)
    def stop_run(run_id: RunId):
        """Asks a live run to stop (the app's Stop button): its logger hears
        of it on its next upload, through run.should_stop()."""
        try:
            run, change = store.request_stop(run_id)
        except RunNotLive:
            raise HTTPException(status_code=409, detail="Only a live run can be stopped")
        publish([change])
        return run

    @app.post("/api/runs/{run_id}/thin", dependencies=auth)
    def thin_run(run_id: RunId, maxPoints: MaxPoints = 1000):
        """Thins out an ended run to save space (Store.thin_run)."""
        try:
            run, freed, change = store.thin_run(run_id, maxPoints)
        except RunNotEnded:
            raise HTTPException(status_code=409, detail="Only a run that has ended can be thinned")
        publish([change])
        return {"run": run, "freed": freed}

    @app.get("/api/storage", dependencies=auth)
    def storage():
        return store.storage()

    @app.post("/api/storage/thin", dependencies=auth)
    def thin_older(olderThanDays: Annotated[float, Query(ge=0, le=36_500)],
                   maxPoints: MaxPoints = 1000):
        """Thins every run that ended more than olderThanDays ago."""
        count, freed, changes = store.thin_older(timedelta(days=olderThanDays), maxPoints)
        publish(changes)
        return {"thinned": count, "freed": freed}

    @app.post("/api/storage/delete", dependencies=auth)
    def delete_runs(body: DeleteRunsIn):
        """Deletes the given runs at once (the app's "Delete old runs"), in
        one transaction. Live and queued runs are kept, and ids it doesn't
        know are passed over: both are counted as skipped."""
        deleted, freed, skipped, changes = store.delete_runs(body.runIds)
        publish(changes)
        return {"deleted": deleted, "freed": freed, "skipped": skipped}

    @app.post("/api/storage/compact", dependencies=auth)
    async def compact():
        return await run_in_threadpool(store.compact)

    # Backups (the app's "Download a backup"): the copy is made next to the
    # database, opened, then removed from the disk at once (it is read from
    # the open file), so nothing is left behind even if the download stops.
    backing_up = threading.Lock()  # One copy at a time.

    @app.get("/api/storage/backup", dependencies=auth)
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

    @app.delete("/api/runs/{run_id}", dependencies=auth)
    def delete_run(run_id: RunId):
        publish([store.delete_run(run_id)])
        return Response(status_code=204)

    @app.post("/api/runs/{run_id}/events")
    def post_events(run_id: RunId, body: EventsIn, role: str = Depends(require_writer),
                    x_run_key: RunKey = None):
        publish(store.ingest(run_id, body.events, role, x_run_key))
        # The logger's cue for run.should_stop().
        stop = store.stop_requested(run_id)
        return {"accepted": len(body.events), **({"stop": True} if stop else {})}

    @app.get("/api/runs/{run_id}/metrics", dependencies=readers)
    def metrics(run_id: RunId, maxPoints: MaxPoints = 1000):
        return _plain(store.metrics(run_id, maxPoints))

    @app.get("/api/runs/{run_id}/metrics/points", dependencies=readers)
    def metric_points(run_id: RunId, name: Annotated[str, Query(min_length=1, max_length=200)],
                      after: Annotated[int, Query(ge=-1)] = -1, limit: PageSize = 10_000):
        return _plain(store.metric_points(run_id, name, after, limit))

    @app.get("/api/runs/{run_id}/metrics/summary", dependencies=readers)
    def metric_summary(run_id: RunId):
        return store.metric_summary(run_id)

    @app.get("/api/runs/{run_id}/layers", dependencies=readers)
    def layers(run_id: RunId, maxPoints: MaxPoints = 500):
        return _plain(store.layers(run_id, maxPoints))

    @app.get("/api/runs/{run_id}/grad-norms", dependencies=readers)
    def grad_norms(run_id: RunId):
        return store.grad_norms(run_id)

    @app.get("/api/runs/{run_id}/images", dependencies=readers)
    def images(run_id: RunId):
        return store.images(run_id)

    @app.get("/api/runs/{run_id}/images/snapshot", dependencies=readers)
    def image(run_id: RunId, name: Annotated[str, Query(min_length=1, max_length=200)],
              step: Annotated[Optional[int], Query(ge=0)] = None):
        return _plain(store.image(run_id, name, step))

    @app.get("/api/runs/{run_id}/fields", dependencies=readers)
    def fields(run_id: RunId):
        """The logged fields and their steps (no data)."""
        return _plain(store.fields(run_id))

    @app.get("/api/runs/{run_id}/fields/snapshot", dependencies=readers)
    def field_snapshot(
        run_id: RunId,
        name: Annotated[str, Query(min_length=1, max_length=200)],
        step: Annotated[Optional[int], Query(ge=0)] = None,
    ):
        """One snapshot of a field (the latest without [step])."""
        return _plain(store.field_snapshot(run_id, name, step))

    @app.get("/api/runs/{run_id}/evals", dependencies=readers)
    def evals(run_id: RunId):
        """Validation-set summaries (run.log_eval), per name and step."""
        return _plain(store.items(run_id, "eval"))

    @app.get("/api/runs/{run_id}/output", dependencies=readers)
    def output(run_id: RunId):
        """The latest lines the run's script printed (its output and errors)."""
        return _plain(store.output(run_id))

    @app.get("/api/runs/{run_id}/curves", dependencies=readers)
    def curves(run_id: RunId):
        """Curves (run.log_curve), per name and step."""
        return _plain(store.items(run_id, "curve"))

    def dataset_changed(dataset_id: str, event: str) -> None:
        broadcaster.publish({"type": "dataset", "event": event, "datasetId": dataset_id})

    @app.get("/api/datasets", dependencies=readers)
    def list_datasets():
        """Every dataset, most recently updated first (without previews)."""
        return store.list_datasets()

    @app.get("/api/datasets/{dataset_id}", dependencies=readers)
    def get_dataset(dataset_id: RunId):
        return store.get_dataset(dataset_id)

    @app.put("/api/datasets/{dataset_id}")
    def put_dataset(dataset_id: RunId, body: DatasetIn, role: str = Depends(require_writer)):
        dataset = store.put_dataset(dataset_id, body)
        dataset_changed(dataset_id, "updated")
        # The job token can't read data: not which runs use it, either.
        return dataset if role != "job" else {"id": dataset["id"]}

    @app.delete("/api/datasets/{dataset_id}", dependencies=auth)
    def delete_dataset(dataset_id: RunId):
        store.delete_dataset(dataset_id)
        dataset_changed(dataset_id, "deleted")
        return Response(status_code=204)

    # The board: the app's to-do cards. The app pools every server's cards
    # into one board; each card lives on one server. Main token only.

    def card_changed(card_id: str, event: str) -> None:
        broadcaster.publish({"type": "board", "event": event, "cardId": card_id})

    @app.get("/api/board")
    def list_board(assignedTo: Annotated[Optional[str], Query(max_length=32)] = None,
                   who: Agent = Depends(require_reader)):
        """Every card on this server, by project, column and position.
        assignedTo: a token id, or "me" (an agent token's own cards)."""
        if assignedTo == "me":
            assignedTo = who.token_id or "-"
        return agents.list_board(assignedTo)

    @app.put("/api/board/{card_id}")
    def put_board_card(card_id: RunId, body: BoardCardIn, who: Agent = Depends(require_agent)):
        """Adds a card or replaces it whole (the app makes its id). An agent
        token can only add cards: it changes them with PATCH."""
        existed = agents.get_card(card_id) is not None
        if who.access != "main" and existed:
            raise HTTPException(status_code=409, detail=(
                "This card exists: agents change cards with PATCH /api/board/{id}, "
                "which keeps what the person wrote."))
        store.put_board_card(card_id, body)
        card = agents.get_card(card_id)
        card_changed(card_id, "updated")
        if who.is_agent:
            agents.record(who, "card-updated" if existed else "card-created", "card", card_id,
                          f"{'Saved' if existed else 'Added'} card {body.title}")
            agents_changed("activity")
        return card

    @app.patch("/api/board/{card_id}")
    def patch_board_card(card_id: RunId, body: BoardCardPatch,
                         who: Agent = Depends(require_agent)):
        """An agent's change to a card: move it, add a note, tick or add
        checklist items, link runs. What it doesn't name stays."""
        card = agents.patch_card(card_id, body, who)
        card_changed(card_id, "updated")
        agents_changed("activity")
        return card

    @app.delete("/api/board/{card_id}", dependencies=auth)
    def delete_board_card(card_id: RunId):
        store.delete_board_card(card_id)
        card_changed(card_id, "deleted")
        return Response(status_code=204)

    @app.get("/api/metrics/latest", dependencies=readers)
    def latest_metrics(names: Annotated[str, Query(min_length=1, max_length=2000)]):
        """For sweeps: {run id: {metric: {latest, min}}} for the
        comma-separated metric [names] (at most 20)."""
        wanted = [n.strip() for n in names.split(",") if n.strip()][:20]
        return _plain(store.latest_metrics(wanted))

    @app.websocket("/api/live")
    async def live(websocket: WebSocket):
        """Pushes a message for every change to any run.

        The first message from the client must be {"type": "auth", "token":
        "..."}: browsers can't set headers on WebSockets, and a token in the
        URL would end up in logs.
        """
        address = _client_address(websocket)
        await websocket.accept()
        try:
            hello = await asyncio.wait_for(websocket.receive_json(), timeout=_AUTH_TIMEOUT)
        except Exception:
            await websocket.close(code=4401)
            return
        if not (isinstance(hello, dict) and hello.get("type") == "auth" and token_ok(hello.get("token"))):
            # As for requests: only wrong tokens are throttled.
            if failures.blocked(address):
                await websocket.close(code=4429)
                return
            failures.record(address)
            await websocket.send_json({"type": "error", "message": "Missing or wrong token"})
            await websocket.close(code=4401)
            return
        await websocket.send_json({"type": "ready", "version": __version__})
        generation = main_token["generation"]

        with broadcaster.subscribe() as queue:
            reader = asyncio.create_task(_read_until_closed(websocket))
            try:
                while not reader.done():
                    getter = asyncio.ensure_future(queue.get())
                    done, _ = await asyncio.wait(
                        {getter, reader}, timeout=_PING_INTERVAL, return_when=asyncio.FIRST_COMPLETED
                    )
                    if main_token["generation"] != generation:  # The token was rotated.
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

    return app


async def _read_until_closed(websocket: WebSocket) -> None:
    """Reads (and ignores) client messages until the client disconnects."""
    try:
        while True:
            await websocket.receive_text()
    except (WebSocketDisconnect, RuntimeError):
        return


def _token_hash(token: str) -> str:
    """SHA-256 of a long random token: enough, without a slow password hash."""
    return hashlib.sha256(token.encode()).hexdigest()
