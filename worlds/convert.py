"""Turns what an Astra Terrain project exported into a world for Oxygen3D.

    python3 worlds/convert.py FOLDER SIZE_KM [OUT_FOLDER]

FOLDER holds land, biomes, moisture and temperature as 16-bit PNG, and log.txt
with what `astra-terrain --run` printed. Needs numpy, ffmpeg and Odin; the water
comes from tools/rivers. Writes into OUT_FOLDER:

    world.json   size and heights
    height.r16   ground
    level.r16    surface of the water; below the ground where there is none
    cover.rgba   forest, moisture, cold, sand      (half the resolution)
    water.rgba   flow east, flow south, turbulence, waves   (half the resolution)
"""
import json
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

import numpy as np

folder, size = sys.argv[1].rstrip("/") + "/", float(sys.argv[2]) * 1000
out = sys.argv[3].rstrip("/") + "/" if len(sys.argv) > 3 else folder
METRES = 3200.0  # HEIGHT_M in build.py
SEA = 0.15 * METRES
pool = ThreadPoolExecutor(4)
ranges = {m[1]: (float(m[2]), float(m[3])) for m in re.finditer(r"Wrote (\w+)\.png: black is (-?[\d.]+) m, white is (-?[\d.]+) m", open(folder + "log.txt").read())}


def read(name):
    """In metres for heights, 0 to 1 for masks."""
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", folder + name + ".png", "-f", "rawvideo", "-pix_fmt", "gray16le", "-"], capture_output=True, check=True).stdout
    n = int(round((len(raw) / 2) ** 0.5))
    low, high = ranges[name]
    return np.frombuffer(raw, "<u2").reshape(n, n).astype(np.float32) / 65535 * (high - low) + low


def blur(a, radius):
    """Three box blurs, close to a Gaussian."""
    r = max(1, int(round(radius)))

    def rows(part):
        for _ in range(3):
            c = np.cumsum(np.pad(part, ((0, 0), (r + 1, r)), mode="edge"), axis=1, dtype=np.float64)
            part = ((c[:, 2 * r + 1:] - c[:, :-2 * r - 1]) / (2 * r + 1)).astype(np.float32)
        return part

    for _ in range(2):  # along the rows, then the columns
        a = np.vstack(list(pool.map(rows, np.array_split(a, 16)))).T
    return np.ascontiguousarray(a)


def ramp(a, b, x):
    t = np.clip((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)


def nearest(wet, reach):
    """Index of the nearest wet cell and its distance in cells, up to `reach`."""
    n = wet.shape[0]
    index = np.where(wet, np.arange(n * n).reshape(n, n), -1)
    yy, xx = np.mgrid[0:n, 0:n].astype(np.int32)
    best = np.where(wet, 0, np.float32(1e9)).astype(np.float32)
    step = 1
    while step * 2 <= reach:
        step *= 2
    while step >= 1:
        for dy in (-step, 0, step):
            for dx in (-step, 0, step):
                if dx == 0 and dy == 0:
                    continue
                ty, tx = slice(max(0, dy), n + min(0, dy)), slice(max(0, dx), n + min(0, dx))
                fy, fx = slice(max(0, -dy), n + min(0, -dy)), slice(max(0, -dx), n + min(0, -dx))
                other = index[fy, fx]
                d = np.hypot(other // n - yy[ty, tx], other % n - xx[ty, tx]).astype(np.float32)
                closer = (other >= 0) & (d < best[ty, tx])
                best[ty, tx][closer] = d[closer]
                index[ty, tx][closer] = other[closer]
        step //= 2
    return index, best


land = read("land") - SEA
moist = read("moisture")
moist = (moist - moist.min()) / (moist.max() - moist.min())
n = land.shape[0]
cell = size / n
here = os.path.dirname(os.path.abspath(__file__))
with tempfile.TemporaryDirectory() as temp:
    # Rivers, lakes and waterfalls come from where rain runs on this very ground.
    subprocess.run(["odin", "build", here + "/../tools/rivers", "-out:" + temp + "/rivers", "-o:speed"], check=True)
    land.tofile(temp + "/land.f32")
    moist.tofile(temp + "/rain.f32")
    subprocess.run([temp + "/rivers", temp + "/land.f32", temp + "/rain.f32", str(size), temp], check=True)
    ground, level = (np.fromfile(temp + "/" + name, "<f4").reshape(n, n) for name in ("ground.f32", "level.f32"))
    run = np.fromfile(temp + "/run.f32", "<f4").reshape(n, n, 4)
    falls = json.load(open(temp + "/falls.json"))
kind = run[..., 3]
wet, sea, lake, river = kind > 0, kind == 1, kind == 2, kind == 3
level = np.where(level > -1e5, level, ground - 30)

# The sea wears a shelf into its coast: shallow at first, then ever steeper.
away = nearest(~sea, 48)[1]
shore = np.minimum(away, 60) * cell
ground = np.where(sea, np.maximum(ground, -(0.4 + 0.018 * shore + (shore / 46) ** 2)), ground).astype(np.float32)

# Half resolution from here.
half = lambda a: (a[0::2, 0::2] + a[1::2, 0::2] + a[0::2, 1::2] + a[1::2, 1::2]) / 4
moist = half(moist)
warm = half(read("temperature") / METRES)
biome = np.round(read("biomes") / METRES * 8).astype(np.int8)
trees = np.isin(biome, (4, 5, 6)).astype(np.float32) + 0.12 * (biome == 3)
gy, gx = np.gradient(ground, cell)
slope = np.hypot(gx, gy)
rng = np.random.default_rng(5)


def patches(scale):
    k = max(2, int(size / scale))
    g = rng.random((k + 2, k + 2)).astype(np.float32)
    t = np.linspace(0, k, n // 2, endpoint=False)
    i = t.astype(int)
    f = (t - i).astype(np.float32)
    f = f * f * (3 - 2 * f)
    rows = g[i] * (1 - f)[:, None] + g[i + 1] * f[:, None]
    return rows[:, i] * (1 - f) + rows[:, i + 1] * f


source, away_wet = nearest(wet, 16)
clearings = 0.5 * patches(420) + 0.3 * patches(170) + 0.2 * patches(70)
forest = half(blur(trees, 3)) * half(1 - ramp(0.55, 0.9, slope)) * ramp(0.30, 0.48, clearings) * half(ramp(2, 6, away_wet).astype(np.float32))
sand = half(blur((biome == 1).astype(np.float32), 1.5) + 0.0) + half(((away_wet < 3) & ~wet & (slope < 0.3)).astype(np.float32)) * 0.5
sand = np.maximum(sand, half(sea.astype(np.float32)))
write = lambda name, channels: np.stack([(np.clip(c, 0, 1) * 255 + 0.5).astype(np.uint8) for c in channels], -1).tofile(out + name)
write("cover.rgba", [forest, moist, np.clip(1 - warm, 0, 1), sand])

# How the water moves goes on beside it, or the banks would slow it down.
moves = np.where((away_wet < 5)[..., None], run.reshape(-1, 4)[np.maximum(source, 0)], np.float32([0, 0, 0, 1]))
waves = np.choose(moves[..., 3].astype(int), (0, 1, 0.22, 0.06)).astype(np.float32)
write("water.rgba", [half(moves[..., 0]) * 0.5 + 0.5, half(moves[..., 1]) * 0.5 + 0.5, half(moves[..., 2]), half(waves)])

low, high = float(min(ground.min(), level.min())), float(max(ground.max(), level.max()))
for name, field in (("height", ground), ("level", level)):
    np.round((field - low) / (high - low) * 65535).astype("<u2").tofile(out + name + ".r16")
json.dump({"size": size, "low": low, "high": high, "height": "height.r16", "level": "level.r16", "cover": "cover.rgba", "water": "water.rgba", "falls": falls},
          open(out + "world.json", "w"), indent=1)

for f in sorted(falls, key=lambda f: -f["width"] * (f["top"] - f["bottom"]))[:8]:
    print("waterfall %.4f %.4f  %.0f m high, %.0f m wide" % (f["x"], f["y"], f["top"] - f["bottom"], f["width"]))
print("land %.1f km2, forest %.1f km2, lakes %.2f km2, rivers %.2f km2, top %.0f m" % (
    (~sea).mean() * size**2 / 1e6, (forest > 0.5).mean() * size**2 / 1e6, lake.mean() * size**2 / 1e6, river.mean() * size**2 / 1e6, ground.max()))
