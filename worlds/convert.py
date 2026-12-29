"""Turns the height map of a terrain program into a world for Oxygen3D.

    python3 worlds/convert.py FOLDER SIZE_KM OUT_FOLDER [BLACK_M WHITE_M]

FOLDER holds height.png (16 bits) or height.exr and, if there are any, the masks
flow.png and sediment.png. BLACK_M and WHITE_M are the metres of 0 and 1; map.json
in FOLDER may give them as "black" and "white" instead. Ground below 0 m is drawn as
a plain. Needs numpy, ffmpeg and, for EXR, OpenCV. Writes into OUT_FOLDER:

    world.json   size and heights
    height.r16   ground
    cover.rgba   forest, moisture, cold, sand      (half the resolution)
"""
import json
import os
import subprocess
import sys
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


ground = read("height") * (white - black) + black
if ground.shape[0] % 2:  # some programs add one row and column
    ground = ground[:-1, :-1]
ground = calm(ground)
n = ground.shape[0]
cell = size / n

# Half resolution from here.
half = lambda a: (a[0::2, 0::2] + a[1::2, 0::2] + a[0::2, 1::2] + a[1::2, 1::2]) / 4
tall = half(ground)
gy, gx = np.gradient(ground, cell)
steep = half(np.hypot(gx, gy))
# Colder with height, a little warmer on slopes that face south.
broad = blur(tall, 6)
south = np.clip(-np.gradient(broad, cell * 2)[0], -1, 1)
cold = np.clip(0.36 + 0.00034 * np.maximum(broad, 0) + 0.08 * (patches(1800, n // 2) - 0.5) + 0.04 * (patches(300, n // 2) - 0.5) - 0.06 * south, 0, 1)

# Rain falls in broad regions and more of it where the air has to climb.
flow, soil = read("flow", n // 2), read("sediment", n // 2)
moist = 0.25 + 0.35 * patches(9000, n // 2) + 0.15 * patches(2500, n // 2) + 0.25 * ramp(100, 900, tall)
moist = np.clip(moist + (0 if flow is None else 0.2 * flow), 0, 1)
# Trees like damp ground that holds soil; storms and herds keep clearings open.
clearings = 0.45 * patches(1300, n // 2) + 0.3 * patches(420, n // 2) + 0.15 * patches(170, n // 2) + 0.1 * patches(70, n // 2)
growth = clearings + 0.35 * (moist - 0.5) + (0 if soil is None else 0.08 * soil)
forest = ramp(0.42, 0.58, growth) * ramp(0.95, 0.55, steep) * ramp(0.76, 0.66, cold) * ramp(1.5, 6, tall)
# Low and flat ground is sandy in places, the plain below it everywhere.
sand = np.maximum(ramp(7, 3, tall) * ramp(0.35, 0.12, steep) * ramp(0.25, 0.45, patches(900, n // 2)), half((ground <= 0).astype(np.float32)))
write = lambda name, channels: np.stack([(np.clip(c, 0, 1) * 255 + 0.5).astype(np.uint8) for c in channels], -1).tofile(out + name)
write("cover.rgba", [forest, moist, cold, sand])

low, high = float(ground.min()), float(ground.max())
np.round((ground - low) / (high - low) * 65535).astype("<u2").tofile(out + "height.r16")
json.dump({"size": size, "low": low, "high": high, "height": "height.r16", "cover": "cover.rgba"}, open(out + "world.json", "w"), indent=1)
print("land %.1f km2, forest %.1f km2, top %.0f m" % ((ground > 0).mean() * size**2 / 1e6, (forest > 0.5).mean() * size**2 / 1e6, high))
