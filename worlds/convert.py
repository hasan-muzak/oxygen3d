"""Turns the height map of a terrain program into a world for Oxygen3D.

    python3 worlds/convert.py FOLDER SIZE_KM OUT_FOLDER [BLACK_M WHITE_M]

FOLDER holds height.png (16 bits) or height.exr and, if there are any, the masks
flow.png and sediment.png. BLACK_M and WHITE_M are the metres above the sea of 0
and 1; map.json in FOLDER may give them as "black" and "white" instead. Needs numpy,
ffmpeg, Odin and, for EXR, OpenCV; the water comes from tools/rivers. Writes into OUT_FOLDER:

    world.json   size and heights
    height.r16   ground
    level.r16    surface of the water; below the ground where there is none
    cover.rgba   forest, moisture, cold, sand      (half the resolution)
    water.rgba   flow east, flow south, turbulence, waves   (half the resolution)
"""
import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

import numpy as np

folder, size, out = sys.argv[1].rstrip("/") + "/", float(sys.argv[2]) * 1000, sys.argv[3].rstrip("/") + "/"
if len(sys.argv) > 5:
    black, white = float(sys.argv[4]), float(sys.argv[5])
else:
    black, white = (json.load(open(folder + "map.json"))[k] for k in ("black", "white"))
os.makedirs(out, exist_ok=True)
pool = ThreadPoolExecutor(4)


def read(name, n=0):
    """A square picture, `n` pixels wide if given; None if there is none."""
    if os.path.exists(folder + name + ".exr"):  # ffmpeg cannot read a lone red channel
        os.environ["OPENCV_IO_ENABLE_OPENEXR"] = "1"
        import cv2
        a = cv2.imread(folder + name + ".exr", cv2.IMREAD_UNCHANGED)
        a = a[..., 2] if a.ndim == 3 else a
        return np.ascontiguousarray(cv2.resize(a, (n, n), interpolation=cv2.INTER_AREA) if n else a, np.float32)
    if not os.path.exists(folder + name + ".png"):
        return None
    scale = ["-vf", f"scale={n}:{n}:flags=bicubic"] if n else []
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", folder + name + ".png", *scale, "-f", "rawvideo", "-pix_fmt", "gray16le", "-"], capture_output=True, check=True).stdout
    n = int(round((len(raw) / 2) ** 0.5))
    return np.frombuffer(raw, "<u2").reshape(n, n).astype(np.float32) / 65535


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


def calm(a):
    """Takes out ripples of two cells, which erosion leaves on slopes at their limit."""
    for _ in range(2):  # along the rows, then the columns
        p = np.pad(a, ((0, 0), (2, 2)), mode="edge")
        a = ((10 * p[:, 2:-2] + 4 * (p[:, 1:-3] + p[:, 3:-1]) - p[:, :-4] - p[:, 4:]) / 16).T
    return np.ascontiguousarray(a, np.float32)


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


rng = np.random.default_rng(5)


def patches(scale, n):
    """Smooth noise from 0 to 1 with spots `scale` metres wide."""
    k = max(2, int(size / scale))
    g = rng.random((k + 2, k + 2)).astype(np.float32)
    t = np.linspace(0, k, n, endpoint=False)
    i = t.astype(int)
    f = (t - i).astype(np.float32)
    f = f * f * (3 - 2 * f)
    rows = g[i] * (1 - f)[:, None] + g[i + 1] * f[:, None]
    return rows[:, i] * (1 - f) + rows[:, i + 1] * f


land = read("height") * (white - black) + black
if land.shape[0] % 2:  # some programs add one row and column
    land = land[:-1, :-1]
land = calm(land)
n = land.shape[0]
cell = size / n
# Rain falls in broad regions and more of it where the air has to climb.
moist = 0.25 + 0.35 * patches(9000, n) + 0.15 * patches(2500, n) + 0.25 * ramp(100, 900, land)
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
tall = half(ground)
gy, gx = np.gradient(ground, cell)
slope = np.hypot(gx, gy)
steep = half(slope)
# Colder with height, a little warmer on slopes that face south.
broad = blur(tall, 6)
south = np.clip(-np.gradient(broad, cell * 2)[0], -1, 1)
cold = np.clip(0.36 + 0.00034 * np.maximum(broad, 0) + 0.08 * (patches(1800, n // 2) - 0.5) + 0.04 * (patches(300, n // 2) - 0.5) - 0.06 * south, 0, 1)

source, away_wet = nearest(wet, 16)
near = half(ramp(120, 0, away_wet * cell).astype(np.float32))
flow, soil = read("flow", n // 2), read("sediment", n // 2)
moist = np.clip(half(moist) + 0.25 * near + (0 if flow is None else 0.2 * flow), 0, 1)
# Trees like damp ground that holds soil; storms and herds keep clearings open.
clearings = 0.45 * patches(1300, n // 2) + 0.3 * patches(420, n // 2) + 0.15 * patches(170, n // 2) + 0.1 * patches(70, n // 2)
growth = clearings + 0.35 * (moist - 0.5) - 0.3 * near + (0 if soil is None else 0.08 * soil)
forest = ramp(0.42, 0.58, growth) * ramp(0.95, 0.55, steep) * ramp(0.76, 0.66, cold) * ramp(1.5, 6, tall) * half(ramp(1, 3, away_wet).astype(np.float32))
# Beaches lie low, flat and close to the sea; banks of rivers are sandy in places.
beach = ramp(7, 3, tall) * ramp(0.35, 0.12, steep) * half(ramp(160, 90, nearest(sea, 32)[1] * cell).astype(np.float32)) * ramp(0.25, 0.45, patches(900, n // 2))
sand = np.maximum(beach, half(((away_wet < 3) & ~wet & (slope < 0.3)).astype(np.float32)) * 0.5)
sand = np.maximum(sand, half(sea.astype(np.float32)))
write = lambda name, channels: np.stack([(np.clip(c, 0, 1) * 255 + 0.5).astype(np.uint8) for c in channels], -1).tofile(out + name)
write("cover.rgba", [forest, moist, cold, sand])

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
