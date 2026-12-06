"""Made-up data for the figures in what-the-numbers-mean.tex.

Writes figure-data.tex (pgfplots tables) and figures/*.png (field maps).
The numbers are invented, but every derived value in the guide (the loss
change, relative L2, RMSE, max error, the spectrum, the drift) is computed
from them here with the same rules as the app.

    .venv/bin/python docs/numbers-guide/make-figure-data.py
"""

import math
from pathlib import Path

import numpy as np
from PIL import Image

HERE = Path(__file__).parent
rng = np.random.default_rng(7)

VIRIDIS = ["440154", "472D7B", "3B528B", "2C728E", "21918C", "28AE80", "5EC962", "ADDC30", "FDE725"]
DIVERGING = ["2166AC", "4393C3", "92C5DE", "D1E5F0", "F7F7F7", "FDDBC7", "F4A582", "D6604D", "B2182B"]


def thin(y, m):
    """The app's thinning: first, last, and each stretch's min and max."""
    n = len(y)
    if n <= m:
        return list(range(n))
    b = (m - 2) // 2
    keep = {0, n - 1}
    edges = np.linspace(1, n - 1, b + 1).astype(int)
    for lo, hi in zip(edges[:-1], edges[1:]):
        seg = np.arange(lo, max(hi, lo + 1))
        keep.add(int(seg[np.argmin(y[seg])]))
        keep.add(int(seg[np.argmax(y[seg])]))
    return sorted(keep)


def table(name, cols, rows):
    body = "\n".join(" ".join(f"{v:.6g}" for v in r) for r in rows)
    return f"\\pgfplotstableread{{\n{' '.join(cols)}\n{body}\n}}\\{name}\n"


out = []
values = {}

# Training loss over 50,000 steps, a second job from step 21,000.
steps = np.arange(0, 50001, 50)
base = 2.3 * np.exp(-steps / 9000) + 0.42 + 0.25 * np.exp(-steps / 40000)
bump = np.where(steps >= 21000, 0.06 * np.exp(-(steps - 21000) / 1500), 0)
train = base + bump + rng.normal(0, 0.035, steps.size) * base
val = base * 1.06 + 0.04 + bump + rng.normal(0, 0.012, steps.size)
keep = thin(train, 300)
out.append(table("losstrain", ["s", "y"], [(steps[i], train[i]) for i in keep]))
vs = np.arange(0, steps.size, 20)
out.append(table("lossval", ["s", "y"], [(steps[i], val[i]) for i in vs]))

# The 60-point preview, and the loss change over its last tenth.
cut = steps <= 30000  # a live run, at step 30,000 of 50,000
pk = thin(train[cut], 60)
prev = train[cut][pk]
n = len(prev)
k = min(max(n // 10, 1), n - 1)
values["latest"] = prev[-1]
values["change"] = prev[-1] - prev[-1 - k]
out.append(table("spark", ["i", "y"], list(enumerate(prev))))

# A loss that diverges: falls, then climbs to ten times its smoothed low.
m = 140
d = np.concatenate([2.0 * np.exp(-np.arange(90) / 25) + 0.08, 0.1 * np.exp(np.arange(50) / 12.5)])
d = d * np.exp(rng.normal(0, 0.06, m))
med = np.array([np.median(d[max(0, i - 8): i + 1]) for i in range(m)])
low = np.minimum.accumulate(med)
start = np.median(d[:9])
fire = next(i for i in range(29, m) if med[i] >= 10 * low[i] and med[i] >= 0.05 * start)
out.append(table("diverge", ["i", "y", "med"], [(i, d[i], med[i]) for i in range(fire + 4)]))
values["divlow"] = low[fire]
values["divfire"] = fire

# Activation histogram of one layer (zeros counted apart), and its grad norm.
acts = np.concatenate([np.zeros(1250), rng.gamma(1.6, 0.55, 8750)])
nz = acts[acts != 0]
counts, edges = np.histogram(nz, bins=32)
out.append(table("hist", ["x", "c"], list(zip((edges[:-1] + edges[1:]) / 2, counts))))
values["zero"] = 1250 / acts.size
gn = 0.05 * np.exp(-np.arange(40) / 30) + 0.03 + rng.normal(0, 0.002, 40)
out.append(table("gradnorm", ["i", "g"], list(enumerate(gn))))
values["gradnorm"] = gn[-1]

# GPU use of two GPUs, sampled every 15 s, at the step training was at.
gs = np.arange(0, 30001, 150)
dips = np.isin(gs // 150 % 34, [0, 1])  # evaluation every ~5,000 steps
g0 = np.clip(np.where(dips, 31, 93) + rng.normal(0, 2.5, gs.size), 0, 100)
g1 = np.clip(np.where(dips, 28, 90) + rng.normal(0, 2.5, gs.size), 0, 100)
out.append(table("gpu", ["s", "a", "b"], list(zip(gs, g0, g1))))

# Memory of the whole job: data loaders start, then a plateau with
# evaluation bumps. Its peak is the Resources card's 9.8 GB.
mem = 7.6 + 1.4 * (1 - np.exp(-gs / 2500)) + np.where(dips, 0.75, 0) + rng.normal(0, 0.05, gs.size)
mem *= 9.8 / mem.max()
out.append(table("mem", ["s", "m"], list(zip(gs, mem))))
values["memlast"] = mem[-1]

# A simulation: energy drifting down slightly, the CFL number under its limit.
t = np.linspace(0, 10, 200)
energy = 1.0 - 0.0005 * t ** 1.4 + rng.normal(0, 0.0006, t.size)
cfl = 0.38 + 0.05 * np.sin(t * 1.7) + 0.02 * np.sin(t * 5.1) + rng.normal(0, 0.006, t.size)
out.append(table("simdata", ["t", "e", "cfl"], list(zip(t, energy, cfl))))
values["energy"] = energy[-1]
values["drift"] = (energy[-1] - energy[0]) / abs(energy[0])

# A 2D field (vorticity-like), a prediction of it, and its spectrum.
N = 128
x = np.arange(N) / N
X, Y = np.meshgrid(x, x, indexing="ij")
kgrid = np.meshgrid(np.fft.fftfreq(N) * N, np.fft.fftfreq(N) * N, indexing="ij")
K = np.hypot(*kgrid)
amp = np.where((K >= 1) & (K <= 48), np.maximum(K, 1) ** -1.9, 0)
truth = np.real(np.fft.ifft2(amp * (rng.normal(size=(N, N)) + 1j * rng.normal(size=(N, N)))))
truth *= 1.25 / truth.std()
err = np.zeros((N, N))
for _ in range(40):
    kx, ky = rng.integers(-9, 10, 2)
    err += rng.normal() * np.cos(2 * math.pi * (kx * X + ky * Y) + rng.uniform(0, 2 * math.pi))
pred = truth + 0.075 * err / err.std()
e = pred - truth
values["rel"] = np.linalg.norm(e) / np.linalg.norm(truth)
values["rmse"] = math.sqrt(np.mean(e ** 2))
values["maxerr"] = np.abs(e).max()
lo, hi = min(pred.min(), truth.min()), max(pred.max(), truth.max())
values["lo"], values["hi"], values["emax"] = lo, hi, np.abs(e).max()


def colour(v, anchors):
    a = np.array([[int(h[i: i + 2], 16) for i in (0, 2, 4)] for h in anchors], float)
    p = np.clip(v, 0, 1) * (len(a) - 1)
    i = np.minimum(p.astype(int), len(a) - 2)
    f = (p - i)[..., None]
    return (a[i] * (1 - f) + a[i + 1] * f).astype(np.uint8)


figs = HERE / "figures"
figs.mkdir(exist_ok=True)
for name, arr, cmap, a, b in [
    ("prediction", pred, VIRIDIS, lo, hi),
    ("truth", truth, VIRIDIS, lo, hi),
    ("error", e, DIVERGING, -values["emax"], values["emax"]),
]:
    img = Image.fromarray(colour((arr.T[::-1] - a) / (b - a), cmap))
    img.resize((256, 256), Image.NEAREST).save(figs / f"{name}.png")

# Energy spectrum, as the logger computes it.
a = truth - truth.mean()
power = np.abs(np.fft.fftn(a) / a.size) ** 2
grids = np.meshgrid(*[np.fft.fftfreq(n) * n for n in a.shape], indexing="ij")
shell = np.rint(np.sqrt(sum(g ** 2 for g in grids))).astype(int).ravel()
kmax = min(a.shape) // 2
spec = np.bincount(shell, weights=power.ravel(), minlength=kmax + 1)[1: kmax + 1]
out.append(table("spectrum", ["k", "E"], [(k + 1, v) for k, v in enumerate(spec) if v > 1e-12]))

# Thinning, shown on 120 points brought down to 22 (10 stretches).
r = np.random.default_rng(4)
ti = np.arange(120)
ty = 1.6 * np.exp(-3 * ti / 120) + 0.35 + 0.12 * np.sin(40 * ti / 120) + r.normal(0, 0.07, 120)
ty[77] += 0.9
tk = thin(ty, 22)
out.append(table("thinall", ["i", "y"], list(zip(ti, ty))))
out.append(table("thinkept", ["i", "y"], [(i, ty[i]) for i in tk]))

# Colour bars.
ramp = np.tile(np.linspace(0, 1, 256), (8, 1))
Image.fromarray(colour(ramp, VIRIDIS)).save(figs / "bar-viridis.png")
Image.fromarray(colour(ramp, DIVERGING)).save(figs / "bar-diverging.png")

(HERE / "figure-data.tex").write_text("% Written by make-figure-data.py.\n" + "".join(out))
for k_, v in values.items():
    print(f"{k_:9s} {v:.4g}")
