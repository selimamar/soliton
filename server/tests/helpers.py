"""Runs, points and requests the API tests share."""

import math

from fastapi.testclient import TestClient


ARCHITECTURE = {
    "name": "TinyNet",
    "type": "TinyNet",
    "ownParameters": 0,
    "children": [
        {"name": "fc1", "type": "Linear", "ownParameters": 80, "children": []},
        {"name": "fc2", "type": "Linear", "ownParameters": 11, "children": []},
    ],
    # The layers in the order they ran, for the app's network diagram: kept
    # as the logger sent them.
    "input": {"shape": [8], "tokens": False, "width": 8},
    "flow": [
        {"name": "fc1", "type": "Linear", "kind": "linear", "shape": [10], "width": 10,
         "parameters": 90},
        {"name": "fc2", "type": "Linear", "kind": "linear", "shape": [1], "width": 1,
         "parameters": 11},
    ],
}
# The data and the loss come first; the app shows them in this order.
HYPERPARAMETERS = {
    "Training samples": "50,000",
    "Validation samples": "10,000",
    "Loss": "CrossEntropyLoss",
    "Optimizer": "AdamW",
    "Learning rate": "0.0003",
}


def create_run(client, run_id="tiny-1", **fields):
    body = {
        "name": "tiny",
        "project": "tests",
        "host": "Sherlock",
        "totalSteps": 1000,
        "totalEpochs": 10,
        "hyperparameters": HYPERPARAMETERS,
        "architecture": ARCHITECTURE,
        **fields,
    }
    response = client.put(f"/api/runs/{run_id}", json=body)
    assert response.status_code == 200, response.text
    return response.json()


def send(client, events, run_id="tiny-1"):
    response = client.post(f"/api/runs/{run_id}/events", json={"events": events})
    assert response.status_code == 200, response.text
    return response.json()


def metrics(step, epoch=None, **values):
    event = {"type": "metrics", "step": step, "values": {k.replace("__", "/"): v for k, v in values.items()}}
    if epoch is not None:
        event["epoch"] = epoch
    return event


def layer(name, grad=0.5, step_value=1.0):
    return {
        "layerName": name,
        "activationMean": 0.1 * step_value,
        "activationStd": 1.0,
        "gradNorm": grad,
        "deadFraction": 0.25,
        "activationHistogram": {"min": -1.0, "max": 1.0, "counts": [1, 2, 3], "zeroCount": 4},
    }


def field(step, name="u", shape=(2, 3), target=True, frames=1, **stats):
    import base64
    import struct

    count = frames * math.prod(shape)
    data = base64.b64encode(struct.pack(f"<{count}H", *(i % 65535 for i in range(count)))).decode()
    return {"type": "field", "step": step, "name": name, "kind": "output", "shape": list(shape),
            "originalShape": [s * 2 for s in shape], "frames": frames, "min": -1.0, "max": 1.0,
            "prediction": data, "target": data if target else None,
            "stats": stats or {"relL2": 0.5 / (step + 1)}}
PREVIEW = {"name": "sample 0, w", "shape": [2, 2], "min": -1.0, "max": 1.0,
           "data": "AAD//wAA//8="}
DATASET = {
    "name": "ns2d-vorticity", "version": "v3", "samples": 10000,
    "splits": {"train": 8000, "val": 1000, "test": 1000}, "sampleShape": [64, 64, 50],
    "sizeBytes": 42_000_000_000, "format": "HDF5", "location": "/scratch/ns2d/v3.h5",
    "host": "Sherlock", "source": "Simulated", "fingerprint": "a41f",
    "variables": [{"name": "w", "description": "vorticity", "min": -4.1, "max": "NaN"}],
    "previews": [PREVIEW],
}


def output(start, *lines):
    return {"type": "output", "start": start, "lines": list(lines)}


def big_run(client, run_id, steps=3000, fields=3, status="finished"):
    create_run(client, run_id)
    events = [metrics(step, train__loss=1.0 / (step + 1)) for step in range(steps)]
    if steps > 1500:
        events[1500] = metrics(1500, train__loss="NaN")  # A spike that must survive.
    events += [field(s) for s in range(fields)]
    for start in range(0, len(events), 4000):
        send(client, events[start:start + 4000], run_id=run_id)
    if status:
        send(client, [{"type": "status", "status": status}], run_id=run_id)
QUEUED_SLURM = {"jobId": "555", "jobName": "tiny", "state": "PENDING", "reason": "Priority",
                "submitTime": "2026-11-12T08:30:00Z", "cpus": "4", "memory": "16G"}


def queue_job(client, run_id="queued-555", **slurm):
    response = client.put(f"/api/runs/{run_id}", json={
        "name": "tiny", "project": "tests", "host": "Sherlock", "queued": True,
        "startedAt": "2026-11-12T08:30:00Z", "system": {"slurm": {**QUEUED_SLURM, **slurm}},
    })
    assert response.status_code == 200, response.text
    return response.json()


def health(kind="nan", step=120, message="train/loss is NaN at step 120"):
    return {"type": "health", "kind": kind, "step": step, "message": message}


def job_client(app, token):
    return TestClient(app, headers={"Authorization": f"Bearer {token}"})


def _some_runs(client, first: int, last: int):
    """Training runs with a curve, notes and a health warning, and a
    simulation, so every part of a run's description has something."""
    for i in range(first, last):
        run_id = f"run-{i}"
        create_run(client, run_id)
        send(client, [metrics(s, train__loss=2.0 - s / 100) for s in range(80)], run_id=run_id)
        client.patch(f"/api/runs/{run_id}", json={"tags": ["t"], "notes": f"run {i}"})
        send(client, [{"type": "health", "kind": "nan", "step": 3,
                       "message": "Loss became NaN"}], run_id=run_id)
        create_run(client, f"sim-{i}", totalSteps=0,
                   simulation={"tEnd": 10, "monitor": "energy"})
        send(client, [metrics(s, sim__t=0.5 * s, energy=1.0 - 0.01 * s) for s in range(70)],
             run_id=f"sim-{i}")
