"""Turns what an Astra Terrain project exported into a world for Oxygen3D.

    python3 worlds/convert.py FOLDER SIZE_KM [OUT_FOLDER]

FOLDER holds height, water, rivers, lakes, biomes, moisture and temperature as
16-bit PNG, and log.txt with what `astra-terrain --run` printed. Needs numpy and
ffmpeg. Writes into OUT_FOLDER:

    world.json   size and heights
    height.r16   ground
    level.r16    surface of the water; below the ground where there is none
    cover.rgba   forest, moisture, cold, sand      (half the resolution)
    water.rgba   flow east, flow south, turbulence, waves   (half the resolution)
"""
import json
import re
import subprocess
import sys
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


ground = read("height") - SEA
depth = np.maximum(read("water"), 0)
lakes = read("lakes") / METRES
n = ground.shape[0]
cell = size / n
wet = depth > 0.05
level = np.where(wet, ground + depth, 0).astype(np.float32)
sea = wet & (level < 0.6)
level[sea] = 0
river = wet & ~sea & (lakes < 0.5)

# Waterfalls. Where a river runs down a steep slope, its even descent becomes
# steps: calm reaches with a drop between them. The ground follows the river.
source, away = nearest(river, 16)
near = away < 16
smooth_level = blur(np.where(near, level.ravel()[np.maximum(source, 0)], ground), 3)
gy, gx = np.gradient(smooth_level, cell)
descent = np.hypot(gx, gy)
steep = ramp(0.10, 0.22, blur(np.where(river, descent, 0), 4) / np.maximum(blur(river.astype(np.float32), 4), 1e-3)) * river
DROP, EDGE = 34.0, 0.88
part = level / DROP
step = np.floor(part)
stairs = DROP * (step + ramp(EDGE, 0.98, part - step))
shift = np.where(river, (stairs - level) * steep, 0).astype(np.float32)
falls = river & (steep > 0.5) & ((part - step) > EDGE)
banks = blur(shift, 4) / np.maximum(blur(river.astype(np.float32), 4), 1e-3)
moved = np.where(river, shift, banks * ramp(9, 1, away))
ground = ground + moved
# Where rivers of different height meet, needles of rock stay between them.
ground = np.where(near & ~wet, np.minimum(ground, blur(ground, 3) + 6), ground).astype(np.float32)
level = np.where(river, level + shift, level)

# Around water its level goes on for a few cells, so that the shore is where the
# ground meets it. Elsewhere it stays under the ground.
jobs = [pool.submit(nearest, *job) for job in ((wet, 4), (wet, 16), (river, 8), (sea, 8))]
source, away = jobs[0].result()
reached = (away < 4) & ~wet
spread = level.ravel()[np.maximum(source, 0)]
dry = ground - 30
level = np.where(wet, level, np.where(reached & (ground > spread), np.maximum(spread, dry), np.where(reached, ground - 5, dry))).astype(np.float32)
# Under the open sea everywhere below its level.
level = np.where((ground < 0) & ~wet, 0, level)

# Half resolution from here.
half = lambda a: (a[0::2, 0::2] + a[1::2, 0::2] + a[0::2, 1::2] + a[1::2, 1::2]) / 4
moist = read("moisture")
moist = half((moist - moist.min()) / (moist.max() - moist.min()))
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


away_wet = jobs[1].result()[1]
clearings = 0.5 * patches(420) + 0.3 * patches(170) + 0.2 * patches(70)
forest = half(blur(trees, 3)) * half(1 - ramp(0.55, 0.9, slope)) * ramp(0.30, 0.48, clearings) * half(ramp(2, 6, away_wet).astype(np.float32))
sand = half(blur((biome == 1).astype(np.float32), 1.5) + 0.0) + half(((away_wet < 3) & ~wet & (slope < 0.3)).astype(np.float32)) * 0.5
write = lambda name, channels: np.stack([(np.clip(c, 0, 1) * 255 + 0.5).astype(np.uint8) for c in channels], -1).tofile(out + name)
write("cover.rgba", [forest, moist, np.clip(1 - warm, 0, 1), sand])

# The way rivers run, from the slope of their surface, and how rough they are.
source, away = jobs[2].result()
run = blur(np.where(away < 8, level.ravel()[np.maximum(source, 0)], ground), 5)
gy, gx = np.gradient(run, cell)
fall = np.hypot(gx, gy)
speed = np.clip(0.25 + 1.6 * np.sqrt(fall), 0, 1) * (away < 6)
east, south = -gx / np.maximum(fall, 1e-5) * speed, -gy / np.maximum(fall, 1e-5) * speed
rough = np.maximum(ramp(0.02, 0.30, fall) * 0.45, np.minimum(blur(falls.astype(np.float32), 1.5) * 1.6, 1)) * (away < 6)
away_sea = jobs[3].result()[1]
waves = np.where(away_sea < 8, 1.0, np.where(away < 6, 0.06, 0.22)).astype(np.float32)
write("water.rgba", [half(blur(east, 1)) * 0.5 + 0.5, half(blur(south, 1)) * 0.5 + 0.5, half(rough), half(waves)])

low, high = float(min(ground.min(), level.min())), float(max(ground.max(), level.max()))
for name, field in (("height", ground), ("level", level)):
    np.round((field - low) / (high - low) * 65535).astype("<u2").tofile(out + name + ".r16")
json.dump({"size": size, "low": low, "high": high, "height": "height.r16", "level": "level.r16", "cover": "cover.rgba", "water": "water.rgba"},
          open(out + "world.json", "w"), indent=1)

# Places worth a visit, for the log.
def places(mask, weight, count, apart):
    left = np.where(mask, weight, 0).copy()
    for _ in range(count):
        k = int(left.argmax())
        if left.flat[k] <= 0:
            return
        y, x = divmod(k, n)
        yield (x + 0.5) / n, (y + 0.5) / n
        left[max(0, y - apart):y + apart, max(0, x - apart):x + apart] = 0


width = blur(river.astype(np.float32), 6)
for x, y in places(falls, width, 6, n // 24):
    print("waterfall %.4f %.4f  surface %.0f m" % (x, y, level[int(y * n), int(x * n)]))
print("land %.1f km2, forest %.1f km2, lakes %.2f km2, rivers %.2f km2, falls %d cells, top %.0f m" % (
    (~wet).mean() * size**2 / 1e6, (forest > 0.5).mean() * size**2 / 1e6, (wet & (lakes >= 0.5)).mean() * size**2 / 1e6, river.mean() * size**2 / 1e6, falls.sum(), ground.max()))
