"""Datasets and the runs that use them."""

from __future__ import annotations

from fastapi import APIRouter, Depends
from fastapi.responses import Response

from ..schemas import DatasetIn
from .api import Api, RunId


def routes(api: Api) -> APIRouter:
    router = APIRouter()
    store, access = api.store, api.access
    auth = [Depends(access.require_token)]
    readers = [Depends(access.require_reader)]

    def dataset_changed(dataset_id: str, event: str) -> None:
        api.broadcast({"type": "dataset", "event": event, "datasetId": dataset_id})

    @router.get("/api/datasets", dependencies=readers)
    def list_datasets():
        """Every dataset, most recently updated first (without previews)."""
        return store.list_datasets()

    @router.get("/api/datasets/{dataset_id}", dependencies=readers)
    def get_dataset(dataset_id: RunId):
        return store.get_dataset(dataset_id)

    @router.put("/api/datasets/{dataset_id}")
    def put_dataset(dataset_id: RunId, body: DatasetIn, role: str = Depends(access.require_writer)):
        dataset = store.put_dataset(dataset_id, body)
        dataset_changed(dataset_id, "updated")
        # The job token can't read data: not which runs use it, either.
        return dataset if role != "job" else {"id": dataset["id"]}

    @router.delete("/api/datasets/{dataset_id}", dependencies=auth)
    def delete_dataset(dataset_id: RunId):
        store.delete_dataset(dataset_id)
        dataset_changed(dataset_id, "deleted")
        return Response(status_code=204)

    return router
