"""Who may do what: the main token, the job token and agent tokens."""

from __future__ import annotations

import hmac
import json
import logging
import secrets
import threading
import time
from collections import deque
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from typing import Annotated, Optional

from fastapi import Header, HTTPException, Request

from .agents import Agent, AgentStore, normalize_provider, token_hash
from .config import Settings, replace_private
from .middleware import client_address
from .store import Store

log = logging.getLogger(__name__)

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


class Access:
    """The tokens the server takes, and what each may do. The require_*
    methods are the endpoints' dependencies."""

    def __init__(self, store: Store, agents: AgentStore, settings: Settings) -> None:
        self._store, self._agents, self._settings = store, agents, settings
        self.failures = AuthFailures()

        # The main token: the configured one (SOLITON_TOKEN or the token file),
        # unless it was rotated from the app since. Only hashes are kept: the
        # current one, and every token rotated away (never accepted again, even
        # if a config still holds it). A configured token that is neither is one
        # the admin set on purpose, and replaces a rotated one.
        self._retired = set(json.loads(store.setting(RETIRED_TOKENS_KEY) or "[]"))
        rotated, configured = store.setting(MAIN_TOKEN_KEY), token_hash(settings.token)
        if rotated is not None and rotated != configured and configured not in self._retired:
            store.set_setting(MAIN_TOKEN_KEY, None)
            rotated = None
        elif rotated is not None and rotated != configured:
            log.warning("The main token was rotated from the app; the configured one is no "
                        "longer accepted (update SOLITON_TOKEN or the token file).")
        self._main_hash = rotated or configured
        # Goes up with each rotation: live connections made before it are closed.
        self.generation = 0

        # Held while tokens are made or revoked: one made with the old main token
        # as it is rotated away would outlive it.
        self._lock = threading.Lock()

        # The optional job token (the app's Settings → Advanced security): for
        # jobs on clusters, it can do what a logger does (create and update
        # runs, send their events, describe datasets) and list queued jobs
        # (`soliton queue`): not read what was logged, change tags and notes,
        # delete anything or follow live updates. A run that exists it can only
        # change with that run's key (X-Run-Key), which the logger that started
        # it made (Store._check_writer). Only its hash is kept.
        self._job_hash = store.setting(JOB_TOKEN_KEY)

    # Tokens -----------------------------------------------------------------

    def token_ok(self, candidate: object) -> bool:
        # Never an empty token: it is what a request without one sends.
        return isinstance(candidate, str) and bool(candidate) and hmac.compare_digest(
            token_hash(candidate), self._main_hash
        )

    @contextmanager
    def changing_tokens(self, authorization: Optional[str]) -> Iterator[None]:
        """Checks again, now that no rotation is under way, that the request
        has the current main token."""
        with self._lock:
            if not self.token_ok(self.bearer(authorization)):
                raise self.unauthorized()
            yield

    @property
    def has_job_token(self) -> bool:
        return self._job_hash is not None

    def is_job_token(self, candidate: str) -> bool:
        expected = self._job_hash
        return bool(candidate) and expected is not None and hmac.compare_digest(
            token_hash(candidate), expected
        )

    def rotate(self, authorization: Optional[str], revoke_others: bool) -> tuple[str, dict]:
        """A new main token, and which others stopped working with the old
        one (see the endpoint)."""
        revoked = {"agentTokens": 0, "jobToken": False}
        token = secrets.token_urlsafe(32)
        with self.changing_tokens(authorization):
            self._retired.add(self._main_hash)
            self._store.set_setting(RETIRED_TOKENS_KEY, json.dumps(sorted(self._retired)))
            self._store.set_setting(MAIN_TOKEN_KEY, token_hash(token))
            self._main_hash = token_hash(token)
            self.generation += 1
            if revoke_others:
                revoked["agentTokens"] = self._agents.delete_all_tokens()
                revoked["jobToken"] = self.has_job_token
                self._set_job_token(None)
            token_file = self._settings.token_file
            if token_file is not None and token_file.exists():
                replace_private(token_file, token + "\n")
        return token, revoked

    def new_job_token(self, authorization: Optional[str]) -> str:
        token = secrets.token_urlsafe(32)
        with self.changing_tokens(authorization):
            self._set_job_token(token_hash(token))
        return token

    def delete_job_token(self, authorization: Optional[str]) -> None:
        with self.changing_tokens(authorization):
            self._set_job_token(None)

    def _set_job_token(self, hashed: Optional[str]) -> None:
        self._store.set_setting(JOB_TOKEN_KEY, hashed)
        self._job_hash = hashed

    # Requests ---------------------------------------------------------------

    @staticmethod
    def bearer(authorization: Optional[str]) -> str:
        scheme, _, token = (authorization or "").partition(" ")
        return token.strip() if scheme.lower() == "bearer" else ""

    @staticmethod
    def unauthorized() -> HTTPException:
        return HTTPException(status_code=401, detail="Missing or wrong token",
                             headers={"WWW-Authenticate": "Bearer"})

    def throttled(self, address: str) -> Optional[HTTPException]:
        if not self.failures.blocked(address):
            return None
        return HTTPException(status_code=429, detail="Too many wrong tokens; try again in a minute",
                             headers={"Retry-After": str(int(AUTH_FAILURE_WINDOW))})

    def refuse(self, address: str, token: str) -> HTTPException:
        if token:  # No token at all isn't a guess (e.g. a first visit).
            self.failures.record(address)
        return self.unauthorized()

    def stranger(self, address: str, authorization: str) -> Optional[HTTPException]:
        """What to answer an Authorization header without any token the
        server takes; None if it has one. Counts wrong ones as [identify]."""
        token = self.bearer(authorization)
        if token and (self.token_ok(token) or self.is_job_token(token)
                      or self._agents.agent_for(token) is not None):
            return None
        return self.throttled(address) or self.refuse(address, token)

    def identify(self, request: Request, authorization: Optional[str]) -> Agent:
        """Who the token is: the main token ("main"; an agent using it may
        say who it is in X-Soliton-Agent headers), the job token ("job") or
        an agent token ("read" or "agent"). 401 for any other."""
        address = client_address(request)
        token = self.bearer(authorization)
        if self.token_ok(token):
            headers = request.headers
            return Agent(
                access="main",
                name=(headers.get("x-soliton-agent-name") or "")[:100],
                provider=normalize_provider(headers.get("x-soliton-agent")),
                project=(headers.get("x-soliton-agent-project") or "")[:200],
            )
        if token and self.is_job_token(token):
            return Agent(access="job")
        agent = self._agents.agent_for(token) if token else None
        if agent is not None:
            return agent
        raise self.throttled(address) or self.refuse(address, token)

    def require_token(self, request: Request, authorization: Authorization = None) -> Agent:
        """The server's main token (the app's)."""
        who = self.identify(request, authorization)
        if who.access == "job":
            raise HTTPException(status_code=403, detail=JOB_TOKEN_REFUSED)
        if who.access != "main":
            raise HTTPException(status_code=403, detail=AGENT_TOKEN_REFUSED)
        return who

    def require_writer(self, request: Request, authorization: Authorization = None) -> str:
        """The main token or the job token: "main" or "job"."""
        who = self.identify(request, authorization)
        if who.access in ("read", "agent"):
            raise HTTPException(status_code=403, detail=AGENT_TOKEN_REFUSED)
        return who.access

    def require_reader(self, request: Request, authorization: Authorization = None) -> Agent:
        """The main token or an agent token: what reads runs, data and the
        board."""
        who = self.identify(request, authorization)
        if who.access == "job":
            raise HTTPException(status_code=403, detail=JOB_TOKEN_REFUSED)
        return who

    def require_agent(self, request: Request, authorization: Authorization = None) -> Agent:
        """The main token or an agent token with agent access: what writes
        agent notes, updates board cards and suggests runs."""
        who = self.require_reader(request, authorization)
        if who.access == "read":
            raise HTTPException(status_code=403, detail=READ_ONLY_REFUSED)
        return who
