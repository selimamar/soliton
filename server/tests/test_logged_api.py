"""What a run logs besides plain metrics: fields, images, summaries, output."""

import pytest

from helpers import create_run, field, job_client, layer, metrics, output, send


def layer_field(step, layer, position):
    event = field(step, name=f"layers/{layer}", target=False)
    event.update(kind="layer", layer=layer, position=position, reduction="mean of 32 channels",
                 layerShape=[32, 2, 3], stats={})
    return event
SUMMARY = {"kind": "output", "shape": [2, 3], "frames": 1, "layer": None, "position": None}


def test_field_snapshots_are_listed_without_their_data(client):
    create_run(client)
    send(client, [field(0), field(100), field(100, name="p", target=False, relL2="NaN")])
    fields = client.get("/api/runs/tiny-1/fields").json()
    assert fields == [
        {"name": "p", **SUMMARY, "steps": [{"step": 100, "stats": {"relL2": "NaN"}}]},
        {"name": "u", **SUMMARY, "steps": [
            {"step": 0, "stats": {"relL2": 0.5}},
            {"step": 100, "stats": {"relL2": 0.5 / 101}},
        ]},
    ]
    assert client.get("/api/runs/tiny-1").json()["currentStep"] == 100


def test_a_field_snapshot_reads_back_whole(client):
    create_run(client)
    sent = field(100)
    send(client, [field(0), sent])
    latest = client.get("/api/runs/tiny-1/fields/snapshot", params={"name": "u"}).json()
    defaults = {"times": None, "frameStats": {}, "layer": None, "position": None,
                "reduction": None, "layerShape": None, "sample": None, "worstOf": None,
                "extent": None, "axes": None, "spectrum": None}
    assert latest == {**defaults, **{k: v for k, v in sent.items() if k != "type"}}
    first = client.get("/api/runs/tiny-1/fields/snapshot", params={"name": "u", "step": 0})
    assert first.json()["step"] == 0
    missing = client.get("/api/runs/tiny-1/fields/snapshot", params={"name": "u", "step": 5})
    assert missing.status_code == 404
    assert client.get("/api/runs/tiny-1/fields/snapshot", params={"name": "v"}).status_code == 404
    assert client.get("/api/runs/nope/fields").status_code == 404


def test_a_resent_snapshot_replaces_itself(client):
    create_run(client)
    send(client, [field(0, relL2=0.9)])
    send(client, [field(0, relL2=0.1)])
    assert client.get("/api/runs/tiny-1/fields").json()[0]["steps"] == [
        {"step": 0, "stats": {"relL2": 0.1}}
    ]


@pytest.mark.parametrize("change", [
    {"shape": [2, 4]},                 # Data too short for the shape.
    {"shape": [1, 1, 2, 3]},           # 4D.
    {"shape": [513, 1]},               # Too big.
    {"frames": 2},                     # Data for one frame only.
    {"times": [0.0, 1.0]},             # Two times, one frame.
    {"frameStats": {"relL2": [1, 2]}},
    {"kind": "layer"},                 # Without its layer.
    {"prediction": "not base64!"},
    {"target": "AAAA"},                # Target of another size.
])
def test_bad_field_snapshots_are_rejected(client, change):
    create_run(client)
    response = client.post("/api/runs/tiny-1/events", json={"events": [{**field(0), **change}]})
    assert response.status_code == 422


def test_deleting_a_run_deletes_its_fields(client):
    create_run(client)
    send(client, [field(0)])
    client.delete("/api/runs/tiny-1")
    create_run(client)
    assert client.get("/api/runs/tiny-1/fields").json() == []


def test_rollouts_and_3d_fields(client):
    create_run(client)
    rollout = {**field(0, name="u(t)", frames=4), "times": [0, 0.1, 0.2, 0.3],
               "frameStats": {"relL2": [0.01, 0.02, 0.04, "NaN"]}}
    volume = field(0, name="p", shape=(4, 5, 6))
    send(client, [rollout, volume])
    fields = {f["name"]: f for f in client.get("/api/runs/tiny-1/fields").json()}
    assert (fields["u(t)"]["frames"], fields["p"]["shape"]) == (4, [4, 5, 6])
    back = client.get("/api/runs/tiny-1/fields/snapshot", params={"name": "u(t)"}).json()
    assert back["times"] == [0, 0.1, 0.2, 0.3]
    assert back["frameStats"] == {"relL2": [0.01, 0.02, 0.04, "NaN"]}
    # 65 frames of 512 x 512: over the 16M cap (checked before the data is read).
    huge = {**field(1, name="big", target=False), "shape": [512, 512], "frames": 65}
    assert client.post("/api/runs/tiny-1/events", json={"events": [huge]}).status_code == 422


def test_layer_snapshots_come_after_outputs_in_model_order(client):
    create_run(client)
    send(client, [layer_field(0, "projection", 5), field(0), layer_field(0, "lifting", 0),
                  layer_field(0, "blocks.0", 1)])
    fields = client.get("/api/runs/tiny-1/fields").json()
    assert [f["name"] for f in fields] == ["u", "layers/lifting", "layers/blocks.0",
                                           "layers/projection"]
    assert fields[1]["layer"] == "lifting" and fields[1]["kind"] == "layer"
    snapshot = client.get("/api/runs/tiny-1/fields/snapshot",
                          params={"name": "layers/blocks.0"}).json()
    assert snapshot["reduction"] == "mean of 32 channels"
    assert snapshot["layerShape"] == [32, 2, 3]


def test_a_field_keeps_its_domain_and_spectrum(client):
    create_run(client)
    sent = {**field(0), "extent": [[0, 6.28], [0, 1]], "axes": ["x", "y"],
            "spectrum": {"k": [1, 2, 3], "prediction": [1.0, 0.1, "NaN"], "target": [1.0, 0.2, 0.01]}}
    send(client, [sent])
    back = client.get("/api/runs/tiny-1/fields/snapshot", params={"name": "u"}).json()
    assert back["extent"] == [[0, 6.28], [0, 1]] and back["axes"] == ["x", "y"]
    assert back["spectrum"]["prediction"] == [1.0, 0.1, "NaN"]
    bad = {**field(1), "axes": ["x"]}  # One name for two axes.
    assert client.post("/api/runs/tiny-1/events", json={"events": [bad]}).status_code == 422


def test_a_validation_set_and_its_worst_samples(client):
    create_run(client)
    worst = {**field(5, name="worst/u/1"), "kind": "worst", "layer": "u #1", "position": 1,
             "sample": 17, "worstOf": "u"}
    summary = {"type": "eval", "step": 5, "name": "u", "count": 200,
               "stats": {"median": 0.02, "p90": 0.05, "max": "NaN"},
               "histogram": {"edges": [0.01, 0.1, 1], "counts": [150, 50]},
               "worst": [{"rank": 1, "sample": 17, "relL2": 0.3}]}
    send(client, [field(5), worst, summary])
    assert client.get("/api/runs/tiny-1/evals").json() == [{"name": "u", "steps": [
        {"step": 5, "count": 200, "stats": {"median": 0.02, "p90": 0.05, "max": "NaN"},
         "histogram": {"edges": [0.01, 0.1, 1], "counts": [150, 50]},
         "worst": [{"rank": 1, "sample": 17, "relL2": 0.3}]},
    ]}]
    fields = client.get("/api/runs/tiny-1/fields").json()
    assert [f["name"] for f in fields] == ["u", "worst/u/1"], "worst samples after outputs"
    assert fields[1]["worstOf"] == "u" and fields[1]["kind"] == "worst"


def test_curves_and_fourier_weights(client):
    create_run(client)
    curve = {"type": "curve", "step": 3, "name": "error vs resolution", "x": [32, 64, 128],
             "y": [0.03, 0.02, "NaN"], "xLabel": "Resolution", "yLabel": "Relative L2",
             "trainRange": [32, 64]}
    weights = {**field(3, name="weights/blocks.0.weights1", target=False), "kind": "weights",
               "layer": "blocks.0.weights1", "position": 0, "stats": {}}
    send(client, [curve, weights])
    (stored,) = client.get("/api/runs/tiny-1/curves").json()
    assert stored["steps"][0]["y"] == [0.03, 0.02, "NaN"]
    assert stored["steps"][0]["trainRange"] == [32, 64]
    assert client.get("/api/runs/tiny-1/fields").json()[0]["kind"] == "weights"
    bad = {**curve, "y": [1]}
    assert client.post("/api/runs/tiny-1/events", json={"events": [bad]}).status_code == 422


def test_latest_and_best_metrics_across_runs(client):
    create_run(client, run_id="a")
    create_run(client, run_id="b")
    send(client, [metrics(0, val__rel_l2=0.5), metrics(10, val__rel_l2=0.1),
                  metrics(20, val__rel_l2=0.2, perf__inference_s=0.01)], run_id="a")
    send(client, [metrics(0, val__rel_l2="NaN")], run_id="b")
    latest = client.get("/api/metrics/latest", params={"names": "val/rel_l2,perf/inference_s"})
    assert latest.json() == {
        "a": {"val/rel_l2": {"latest": 0.2, "min": 0.1},
              "perf/inference_s": {"latest": 0.01, "min": 0.01}},
        "b": {"val/rel_l2": {"latest": "NaN", "min": None}},
    }


def test_deleting_a_run_deletes_its_evals_and_curves(client):
    create_run(client)
    send(client, [{"type": "curve", "step": 0, "name": "c", "x": [1], "y": [2]}])
    client.delete("/api/runs/tiny-1")
    create_run(client)
    assert client.get("/api/runs/tiny-1/curves").json() == []


def test_a_simulation_is_a_run_with_its_simulated_time(client):
    assert create_run(client)["simulation"] is None, "a training run"
    sim = {"tEnd": 10, "cflLimit": 1.0, "monitor": "energy"}
    created = create_run(client, "kh-1", hyperparameters={"Re": "10000"}, totalSteps=0,
                         simulation=sim)
    assert created["simulation"] == {**sim, "time": None, "preview": []}
    send(client, [metrics(i, sim__t=0.5 * i, energy=1.0 - 0.01 * i, cfl=0.4) for i in range(5)],
         run_id="kh-1")
    run = client.get("/api/runs/kh-1").json()
    assert run["simulation"]["time"] == 2.0, "the latest simulated time"
    assert run["simulation"]["preview"] == [1.0, 0.99, 0.98, 0.97, 0.96]
    assert run["lossPreview"] == []
    names = {s["name"] for s in client.get("/api/runs/kh-1/metrics").json()}
    assert {"sim/t", "energy", "cfl"} <= names, "values are ordinary metrics"


def test_a_diverged_simulation_stays_diverged(client):
    create_run(client, "burgers", simulation={"tEnd": 1})
    send(client, [metrics(0, sim__t=0.8, energy="NaN"),
                  {"type": "status", "status": "crashed", "diverged": True,
                   "message": "Diverged at t = 0.8: energy is NaN"}], run_id="burgers")
    run = client.get("/api/runs/burgers").json()
    assert run["status"] == "crashed" and run["simulation"]["diverged"] is True
    assert run["statusMessage"].startswith("Diverged")
    # The logger resending the description doesn't forget it.
    assert create_run(client, "burgers", simulation={"tEnd": 1})["simulation"]["diverged"] is True
    # A training run's crash is never a divergence.
    create_run(client)
    send(client, [{"type": "status", "status": "crashed", "diverged": True}])
    assert client.get("/api/runs/tiny-1").json()["simulation"] is None
    client.delete("/api/runs/burgers")
    assert client.get("/api/runs/burgers").status_code == 404


def test_bad_simulation_settings_are_rejected(client):
    for bad in ({"tEnd": 0}, {"tEnd": "NaN"}, {"cflLimit": -1}, {"monitor": ""}):
        response = client.put("/api/runs/s", json={"name": "s", "simulation": bad})
        assert response.status_code == 422, bad


def test_a_runs_output_is_kept_in_order_and_resending_is_harmless(client):
    create_run(client)
    assert client.get("/api/runs/tiny-1/output").json() == {"lines": [], "total": 0}
    send(client, [output(0, "epoch 1", "epoch 2")])
    send(client, [output(2, "Traceback (most recent call last):", "RuntimeError: NaN")])
    send(client, [output(2, "Traceback (most recent call last):", "RuntimeError: NaN")])
    got = client.get("/api/runs/tiny-1/output").json()
    assert got == {
        "lines": ["epoch 1", "epoch 2", "Traceback (most recent call last):",
                  "RuntimeError: NaN"],
        "total": 4,
    }
    assert client.get("/api/runs/nope/output").status_code == 404


def test_only_the_latest_output_lines_are_kept(client):
    create_run(client)
    send(client, [output(0, *[f"line {i}" for i in range(1000)])])
    send(client, [output(1000, *[f"line {i}" for i in range(1000, 1500)])])
    got = client.get("/api/runs/tiny-1/output").json()
    assert got["total"] == 1500 and len(got["lines"]) == 1000
    assert (got["lines"][0], got["lines"][-1]) == ("line 500", "line 1499")


def test_every_point_of_a_metric_reads_back_a_page_at_a_time(client):
    create_run(client)
    send(client, [metrics(step, train__loss=1.0 / (step + 1)) for step in range(25)]
         + [metrics(25, train__loss="NaN")])
    first = client.get("/api/runs/tiny-1/metrics/points",
                       params={"name": "train/loss", "limit": 10}).json()
    assert first["steps"] == list(range(10)) and first["next"] == 9
    assert first["values"][:2] == [1.0, 0.5]
    steps, values, after = [], [], -1
    while after is not None:
        page = client.get("/api/runs/tiny-1/metrics/points",
                          params={"name": "train/loss", "after": after, "limit": 10}).json()
        steps += page["steps"]
        values += page["values"]
        after = page["next"]
    assert steps == list(range(26)) and values[-1] == "NaN", "nothing thinned out"
    empty = client.get("/api/runs/tiny-1/metrics/points", params={"name": "nope"}).json()
    assert empty == {"name": "nope", "steps": [], "values": [], "next": None}
    assert client.get("/api/runs/missing/metrics/points", params={"name": "x"}).status_code == 404


def test_a_runs_metrics_summarised(client):
    create_run(client)
    send(client, [metrics(0, train__loss=2.0, val__accuracy=0.1), metrics(5, train__loss=0.5),
                  metrics(9, train__loss=0.7, val__accuracy=0.9), metrics(10, train__loss="NaN")])
    summary = client.get("/api/runs/tiny-1/metrics/summary").json()
    assert summary["train/loss"] == {"count": 4, "first": 2.0, "firstStep": 0, "final": "NaN",
                                     "finalStep": 10, "min": 0.5, "minStep": 5,
                                     "max": 2.0, "maxStep": 0}
    assert (summary["val/accuracy"]["max"], summary["val/accuracy"]["maxStep"]) == (0.9, 9)


def png(width=2, height=2):
    import base64
    import struct
    import zlib

    def chunk(kind, body):
        return (struct.pack(">I", len(body)) + kind + body
                + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF))

    rows = b"".join(b"\x00" + bytes([200]) * width for _ in range(height))
    data = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
    return base64.b64encode(data).decode()


def image(step, name="phase portrait", caption=None, **fields):
    return {"type": "image", "step": step, "name": name, "format": "png", "width": 2,
            "height": 2, "caption": caption, "data": png(), **fields}


def test_images_are_kept_by_step_and_read_back(client):
    create_run(client)
    send(client, [image(0, caption="epoch 0"), image(100, caption="epoch 1"),
                  image(100, name="confusion")])
    assert client.get("/api/runs/tiny-1/images").json() == [
        {"name": "confusion", "steps": [{"step": 100, "width": 2, "height": 2, "caption": None}]},
        {"name": "phase portrait", "steps": [
            {"step": 0, "width": 2, "height": 2, "caption": "epoch 0"},
            {"step": 100, "width": 2, "height": 2, "caption": "epoch 1"}]},
    ]
    latest = client.get("/api/runs/tiny-1/images/snapshot", params={"name": "phase portrait"}).json()
    assert (latest["step"], latest["format"], latest["caption"]) == (100, "png", "epoch 1")
    assert latest["data"] == png()
    first = client.get("/api/runs/tiny-1/images/snapshot",
                       params={"name": "phase portrait", "step": 0}).json()
    assert first["caption"] == "epoch 0"
    missing = client.get("/api/runs/tiny-1/images/snapshot", params={"name": "nope"})
    assert missing.status_code == 404
    assert client.get("/api/runs/tiny-1").json()["currentStep"] == 100


def test_only_png_and_jpeg_files_are_taken(client):
    create_run(client)
    for bad in (image(0, data="not base64!"), image(0, format="jpeg"),
                image(0, data="R0lGODlhAQABAAAAACw="), image(0, format="gif")):
        response = client.post("/api/runs/tiny-1/events", json={"events": [bad]})
        assert response.status_code == 422, bad.get("format")
    assert client.get("/api/runs/tiny-1/images").json() == []


def test_an_image_is_as_big_as_its_own_header_says(client):
    """The size in the file is what the app decodes: a tiny, very
    compressible PNG that says 60000 x 60000 would exhaust the app's memory,
    whatever width and height come with it."""
    import base64 as b64
    import struct

    create_run(client)
    bomb = bytearray(b64.b64decode(png()))
    bomb[16:24] = struct.pack(">II", 60_000, 60_000)
    response = client.post("/api/runs/tiny-1/events", json={"events": [
        image(0, data=b64.b64encode(bytes(bomb)).decode(), width=2, height=2)]})
    assert response.status_code == 422 and "8192" in response.text

    jpeg = (b"\xff\xd8\xff\xe0" + struct.pack(">H", 16) + b"JFIF\x00" + bytes(9)
            + b"\xff\xc0" + struct.pack(">HBHHB", 11, 8, 9000, 20, 1) + bytes(3) + b"\xff\xd9")
    response = client.post("/api/runs/tiny-1/events", json={"events": [
        image(0, format="jpeg", data=b64.b64encode(jpeg).decode(), width=20, height=20)]})
    assert response.status_code == 422 and "20 x 9000" in response.text

    # A claim that disagrees with the file: the file wins.
    send(client, [image(0, width=4000, height=1)])
    assert client.get("/api/runs/tiny-1/images").json()[0]["steps"][0]["width"] == 2


def test_a_job_token_can_send_images(app, client):
    token = client.post("/api/job-token").json()["token"]
    with job_client(app, token) as job:
        create_run(job)
        send(job, [image(0)])
    assert len(client.get("/api/runs/tiny-1/images").json()) == 1


def test_storage_counts_images_and_thinning_keeps_the_latest(client):
    create_run(client)
    send(client, [image(step) for step in range(5)])
    send(client, [{"type": "status", "status": "finished"}])
    row = client.get("/api/storage").json()["runs"][0]
    assert row["images"] == 5 and row["thinnable"]
    client.post("/api/runs/tiny-1/thin")
    assert [s["step"] for s in client.get("/api/runs/tiny-1/images").json()[0]["steps"]] == [4]
    assert not client.get("/api/storage").json()["runs"][0]["thinnable"]


def test_deleting_a_run_deletes_its_images(client):
    create_run(client)
    send(client, [image(0)])
    client.delete("/api/runs/tiny-1")
    create_run(client)
    assert client.get("/api/runs/tiny-1/images").json() == []


def test_each_series_has_its_mean_over_every_point(client):
    create_run(client)
    send(client, [metrics(step, system__cpu=10.0 if step % 10 else 90.0) for step in range(100)])
    series = {s["name"]: s for s in client.get("/api/runs/tiny-1/metrics", params={"maxPoints": 10}).json()}
    assert series["system/cpu"]["mean"] == pytest.approx(18.0), "not (10 + 90) / 2 as the points suggest"
