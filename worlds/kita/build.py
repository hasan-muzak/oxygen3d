"""Writes the GeoGen project of the demo world and the pictures it starts from.

    python3 worlds/kita/build.py [METRES_PER_PIXEL]     2 for the real map, 4 for a quick look

Writes worlds/kita/geogen/kita.geogen. Open it in GeoGen and choose "Export all";
height.png and the masks land beside it. GeoGen's largest map is 8192 m wide, so
the world of 32 km is made at a quarter of its size, heights as well.
"""
import glob
import json
import math
import os
import struct
import subprocess
import sys
import zlib

import numpy as np

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, here + "/..")
import geogen

PRESETS = "/Applications/GeoGen.app/Contents/Resources/presets_0_4_0/"
PIXEL = float(sys.argv[1]) if len(sys.argv) > 1 else 2.0
EXPORTS = ("height.exr", "flow.png", "sediment.png")
OUT = here + "/geogen/"
SIZE, SCALE, PICTURE = 8192, 4, 2048
LOW, HIGH = -260.0, 2000.0  # metres of the world for black and white in base.png
os.makedirs(OUT, exist_ok=True)
for name in EXPORTS:  # GeoGen asks before it writes over a file
    if os.path.exists(OUT + name):
        os.remove(OUT + name)


def sketch(x, y):
    """How high the land is painted: 0.15 is the shore."""
    def hill(cx, cy, rx, ry, turn=0):
        s, c = math.sin(turn), math.cos(turn)
        dx, dy = x - cx, y - cy
        return np.exp(-(((dx * c + dy * s) / rx) ** 2) - ((dy * c - dx * s) / ry) ** 2)

    land = 0.52 * hill(0.45, 0.42, 0.31, 0.24, 0.35) + 0.42 * hill(0.68, 0.62, 0.20, 0.22) + 0.30 * hill(0.30, 0.60, 0.14, 0.13)
    # The main range bends across the north, a second one runs down the east.
    land += 0.62 * hill(0.36, 0.34, 0.17, 0.055, 0.30) + 0.62 * hill(0.58, 0.44, 0.13, 0.050, 0.85)
    land += 0.34 * hill(0.74, 0.66, 0.12, 0.045, 1.35)
    # A gulf from the south, a fjord in the north, a bay in the east.
    land -= 0.55 * hill(0.46, 0.80, 0.075, 0.17, -0.25) + 0.26 * hill(0.52, 0.16, 0.030, 0.12, 0.25) + 0.30 * hill(0.90, 0.46, 0.09, 0.06)
    islands = np.maximum.reduce([0.42 * hill(0.13, 0.80, 0.075, 0.055, 0.5), 0.34 * hill(0.22, 0.90, 0.045, 0.04),
                  0.36 * hill(0.88, 0.15, 0.06, 0.05), 0.30 * hill(0.46, 0.86, 0.03, 0.03),
                  0.40 * hill(0.12, 0.13, 0.055, 0.065, 0.8), 0.30 * hill(0.93, 0.86, 0.04, 0.05), 0.27 * hill(0.35, 0.93, 0.035, 0.03),
                  0.27 * hill(0.06, 0.52, 0.03, 0.04)])
    edge = np.minimum(np.minimum(x, y), np.minimum(1 - x, 1 - y))
    return np.maximum(land, islands) * np.clip((edge - 0.02) / 0.08, 0, 1)


def chance(x, y, cells, seed):
    """Smooth noise from -1 to 1 with `cells` cells across the map."""
    grid = np.random.default_rng(seed).random((cells + 3, cells + 3))
    u, v = np.clip(x, 0, 1) * cells, np.clip(y, 0, 1) * cells
    i, j = u.astype(int), v.astype(int)
    f, g = u - i, v - j
    f, g = f * f * f * (f * (f * 6 - 15) + 10), g * g * g * (g * (g * 6 - 15) + 10)
    top = grid[j, i] * (1 - f) + grid[j, i + 1] * f
    low = grid[j + 1, i] * (1 - f) + grid[j + 1, i + 1] * f
    return (top * (1 - g) + low * g) * 2 - 1


def cloud(x, y, cells, octaves, seed):
    return sum(chance(x, y, cells << k, seed + k) * 0.5 ** (k + 1) for k in range(octaves))


def picture(name, a):
    """Writes a 16-bit picture. GeoGen keeps pictures by name, so a new one needs a new name."""
    raw = np.round(np.clip(a, 0, 1) * 65535).astype("<u2").tobytes()
    for old in glob.glob(OUT + name + "-*.png"):
        os.remove(old)
    path = f"{OUT}{name}-{zlib.crc32(raw):08x}.png"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray16le", "-s", f"{a.shape[1]}x{a.shape[0]}", "-i", "-", path], input=raw, check=True)
    return path


# The plan: where the land lies, which parts of it are low and where mountains rise.
# GeoGen makes the mountains themselves and lets water cut the valleys.
axis = (np.arange(PICTURE) + 0.5) / PICTURE
x, y = np.meshgrid(axis, axis)
u = x + 0.10 * cloud(x, y, 4, 7, 10) + 0.02 * cloud(x, y, 23, 5, 20)
v = y + 0.10 * cloud(x, y, 4, 7, 30) + 0.02 * cloud(x, y, 23, 5, 40)
plan = sketch(u, v)
land = np.maximum(plan - 0.15, 0) / 0.85
inland = 1 - np.exp(-land * 14)
hills = 0.5 + 0.8 * cloud(x, y, 6, 5, 60)
crest = np.maximum(land - 0.16, 0) / 0.84  # about 1 along the main range
crest = crest ** 1.5 / (1 + 0.15 * crest ** 3)
height = inland * (30 + 260 * np.clip(hills, 0, 1) * np.clip(land * 5, 0.15, 1) + 1150 * crest) - 260 * np.clip((0.15 - plan) / 0.15, 0, 1) ** 0.8
base_picture = picture("base", (height - LOW) / (HIGH - LOW))
rough_picture = picture("rough", np.clip(1.3 * crest ** 0.7 * (0.75 + 0.6 * cloud(x, y, 5, 3, 50)) + 0.10 * inland * np.clip(hills, 0, 1), 0, 1))

# Every kind of node starts as a copy of one in GeoGen's own examples.
pattern = {}
for name in sorted(os.listdir(PRESETS)):
    project = geogen.load(PRESETS + name)
    if project["app_version"] < "0.5":
        continue
    for n in project["graph"]["nodes"]:
        pattern.setdefault(n["type"], n)
for name in sorted(os.listdir(PRESETS)):
    for n in geogen.load(PRESETS + name)["graph"]["nodes"]:
        pattern.setdefault(n["type"], n)
nodes = []


def add(kind, column, row, inputs={}, curves=True, **values):
    me = geogen.copy(pattern.get("Node_" + kind) or {"type": "Node_" + kind, "disabled": False, "on": True, "label": "", "parameters": [],
                     "data": {"preset": {"name": "", "hash": 0}, "curves": {}, "gradients": []}, "curve_datas": {}})
    me.update(id=1000 + len(nodes), pos=("f2", column * 320.0, row * 260.0), links=[], disabled=False, on=True)
    if "preset" in me["data"]:
        me["data"]["preset"] = {"name": "", "hash": 0}
    known = {p["name"]: p for p in me["parameters"]}
    for k, value in values.items():
        if isinstance(value, int) and not isinstance(value, bool):
            value = float(value)
        if k in known:
            known[k].pop("bounds", None)
            known[k]["value"] = value
        else:
            me["parameters"].append({"name": k, "value": value})
    for pin, (source, out) in inputs.items():
        source["links"].append({"from_pin": out, "to_pin": pin, "to_node": me["id"]})
    nodes.append(me)
    return me


def straight(node):
    """Curves of the copied node that change nothing."""
    for name, points in node["data"].get("curves", {}).items():
        flat = "lifetime" in name or "weight" in name.lower()
        node["data"]["curves"][name] = [
            {"value": 1.0 if flat else at, "position": at, "handle_type": "Free",
             "tangent_left": {"mode": "Linear", "delta_time": -0.25, "delta_value": 0.0 if flat else -0.25},
             "tangent_right": {"mode": "Linear", "delta_time": 0.25, "delta_value": 0.0 if flat else 0.25}} for at in (0.0, 1.0)]
    return node


metres = lambda m: m / SCALE
flat = dict(position=("f2", 0.0, 0.0), rotation=0, rotation_pivot=("f2", 0.0, 0.0))
whole = dict(flat, scale=SIZE, flip_horizontal=False, flip_vertical=False, repeat=False)
base = straight(add("Import_Height_Texture", 0, 0, filename=base_picture, amplitude=metres(HIGH - LOW) / SIZE * 100, offset=0, **whole))
rough = straight(add("Import_Height_Texture", 0, 2, filename=rough_picture, amplitude=10, offset=0, **whole))
warp = add("Warp_Noise", 0, 4, scale=1500, amplitude_meters=130, seed=3, octaves=("f2", 0.0, 3.0), roughness=40, **flat)
peaks = straight(add("Heightmap_Noise", 1, 0, {"Background": (base, "Heightmap"), "Modulation": (rough, "Mask R"), "Warp": (warp, "Warp")},
                     scale=1700, amplitude=52, amplitude_modulation=100, warp_amplitude=100, seed=3, octaves=("f2", 0.0, 5.0), noise_type_1="Perlin",
                     noise_type_2="Multifractal", blending_ramp=75, blending_ramp_modulation=0, roughness=45, roughness_modulation=0,
                     input_blend_operation="Add", input_blend_offset_foreground=0, input_blend_offset_background=0, input_blend_smooth_border=0,
                     input_blend_zero_foreground=False, input_blend_intensity=100, input_blend_intensity_modulation=0, **flat))


def rain(column, source, **values):
    """Running water: `min_mip` is the size of the largest valleys it cuts."""
    node = straight(add("Filter_Fluvial_Erosion", column, 0, {"Heightmap": (source, "Heightmap")}, **{**dict(
        relative_max_lifetime=64.6, inertia=95, gravity=45, max_speed=30, water_amount=100, deposit_intensity=46, erode_intensity=80.8, evaporate_speed=100,
        sediment_stabilization=0, sediment_mask_max=1500, humidity_mask_max=3, hq_erosion=True, keep_details=100, wind_intensity=0, warp_intensity=0,
        jitter=0, blending=100, blending_mode="Alpha"), **values}))
    node["data"]["equalizer"] = geogen.Bytes(struct.pack("<20d", *[1.0] * 20))  # all sizes alike
    return node


# Water cuts large valleys first, then the gullies on their sides. What is too steep slides.
valleys = rain(2, peaks, min_mip="_512m", iterations=300, sediment_capacity_factor=45)
gullies = rain(3, valleys, min_mip="_32m", iterations=90, sediment_capacity_factor=22.7, erode_intensity=45, deposit_intensity=90)
slides = add("Filter_Thermal_Erosion", 4, 0, {"Heightmap": (gullies, "Heightmap")}, min_mip="_16m", iterations=60, slope_limit_erosion=48, slope_limit_sediment=38)
view = add("Renderer", 6, 0, {"Heightmap": (slides, "Heightmap")}, water_rendering=True, water_height=metres(-LOW), render_mode="Raymarching")
files = dict(directory="$(projectdir)", sequence=False, first_frame=0, num_frames=1, numbering_offset=0)
add("Export_Heightmap", 6, 2, {"Heightmap": (slides, "Heightmap")}, filename="height", file_type="Exr", **files)
add("Export_Mask", 6, 3, {"Mask": (valleys, "Sediment")}, filename="sediment", file_type="Png", **files)
add("Export_Mask", 6, 4, {"Mask": (valleys, "Humidity")}, filename="flow", file_type="Png", **files)

project = geogen.load(PRESETS + "Highland_01.geogen")
project["graph"] = {"id": 77, "nodes": nodes, "groups": [], "notes": []}
project["settings"].update(terrain_size_in_meters=SIZE, meters_per_pixel=PIXEL, read_only=False)
# GeoGen writes heights as a share of the width of the map.
json.dump({"black": LOW, "white": LOW + SIZE * SCALE}, open(OUT + "map.json", "w"))
open(OUT + "kita.geogen", "wb").write(geogen.dump(project))
print("wrote", OUT + "kita.geogen", len(nodes), "nodes")
