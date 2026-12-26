"""The API's endpoints, a file for each group."""

from fastapi import FastAPI

from . import agents, board, datasets, live, runs, storage, tokens
from .api import Api

__all__ = ["Api", "add_routes"]


def add_routes(app: FastAPI, api: Api) -> None:
    for group in (tokens, agents, runs, storage, datasets, board, live):
        app.include_router(group.routes(api))
