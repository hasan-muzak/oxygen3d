"""Writes kita.astra, the Astra Terrain project of the demo world.

    python3 worlds/kita/build.py LIBRARY.TXT OUT_FOLDER

LIBRARY.TXT is src/editor/library.txt of Astra Terrain. The project also opens
in the editor; its export nodes write into OUT_FOLDER.
"""
import json
import math
import sys

SIZE_KM, HEIGHT_M = 32, 3200
CANVAS = 32
KINDS = {"h": "heightmap", "t": "texture", "c": "cloud", "p": "path", "v": "vector", "k": "kernel"}

library = {}
for line in open(sys.argv[1]):
    parts = line.rstrip("\n").split("|")
    if len(parts) != 5:
        continue
    ports = lambda text: [{"kind": KINDS.get(p[0], "heightmap"), "label": p[2:]} for p in text.split(",") if p]
    library[parts[1]] = (parts[0].split("/")[0], ports(parts[2]), ports(parts[3]), [s[2:] for s in parts[4].split(",") if s])
out = sys.argv[2].rstrip("/")

nodes, links, settings = [], [], []


def add(title, column, row, links_in={}, **values):
    category, inputs, outputs, known = library[title]
    me = len(nodes)
    x, y = 16 + column * 260, 64 + row * 220
    nodes.append({"id": me, "rect": [x, y, x + 192, y + 184], "title": title, "category": category,
                  "inputs": inputs, "outputs": outputs, "folded": False})
    for port, (source, name) in links_in.items():
        links.append({
            "from": {"node": source, "port": [p["label"] for p in nodes[source]["outputs"]].index(name)},
            "to": {"node": me, "port": [p["label"] for p in inputs].index(port.replace("_", " ") if port.replace("_", " ") in [p["label"] for p in inputs] else port)},
        })
    lines = []
    for name, value in values.items():
        name = {k.replace(" ", "_").replace(".", "").replace("-", "_"): k for k in known}[name]
        if isinstance(value, bool):
            value = str(value).lower()
        lines.append(f"{name} = {value}")
    settings.append(lines)
    return me


def sketch(x, y):
    """How high the land is painted: 0.15 is the shore."""
    def hill(cx, cy, rx, ry, turn=0):
        s, c = math.sin(turn), math.cos(turn)
        dx, dy = x - cx, y - cy
        return math.exp(-(((dx * c + dy * s) / rx) ** 2) - ((dy * c - dx * s) / ry) ** 2)

    land = 0.52 * hill(0.45, 0.42, 0.31, 0.24, 0.35) + 0.42 * hill(0.68, 0.62, 0.20, 0.22) + 0.30 * hill(0.30, 0.60, 0.14, 0.13)
    # The main range bends across the north, a second one runs down the east.
    land += 0.62 * hill(0.36, 0.34, 0.17, 0.055, 0.30) + 0.62 * hill(0.58, 0.44, 0.13, 0.050, 0.85)
    land += 0.34 * hill(0.74, 0.66, 0.12, 0.045, 1.35)
    # A gulf from the south, a fjord in the north, a bay in the east.
    land -= 0.55 * hill(0.46, 0.80, 0.075, 0.17, -0.25) + 0.26 * hill(0.52, 0.16, 0.030, 0.12, 0.25) + 0.30 * hill(0.90, 0.46, 0.09, 0.06)
    islands = max(0.42 * hill(0.13, 0.80, 0.075, 0.055, 0.5), 0.34 * hill(0.22, 0.90, 0.045, 0.04),
                  0.36 * hill(0.88, 0.15, 0.06, 0.05), 0.30 * hill(0.46, 0.86, 0.03, 0.03),
                  0.40 * hill(0.12, 0.13, 0.055, 0.065, 0.8), 0.30 * hill(0.93, 0.86, 0.04, 0.05), 0.27 * hill(0.35, 0.93, 0.035, 0.03),
                  0.27 * hill(0.06, 0.52, 0.03, 0.04))
    edge = min(x, y, 1 - x, 1 - y)
    v = max(land, islands) * min(1, max(0, (edge - 0.02) / 0.08))
    return 0 if v < 0.05 else min(v, 1)


paint = " ".join(f"{sketch(i / (CANVAS - 1), j / (CANVAS - 1)):.4f}" for j in range(CANVAS) for i in range(CANVAS))
world = add("WorldSketch", 0, 0, Sketch=paint, Coast_Detail=0.75, Mountain_Height=0.92, Hill_Height=0.32, Spatial_Frequency=9, Seed=21)
regions = add("RegionMap", 0, 1, Region_Centers="0.36 0.70 0.62 0.55 0.74 0.34 0.30 0.42", Border_Wander=0.7)
ridged = add("NoiseRidged", 0, 2, Spatial_Frequency=14, Seed=3)
hills = add("NoiseFbm", 0, 3, Spatial_Frequency=11, Seed=5)
canyon = add("Badlands", 0, 4, Spatial_Frequency=5, Seed=2)
rolling = add("NoiseFbm", 0, 5, Spatial_Frequency=7, Seed=9)
blend = add("RegionBlend", 1, 1, {"regions": (regions, "regions"), "background": (world, "elevation"), "mask": (world, "land_mask"),
            "region 1": (ridged, "output"), "region 2": (ridged, "output"), "region 3": (canyon, "out"), "region 4": (hills, "output")},
            Strength=0.17, Blend_Width=0.05)
# Rain cuts valleys first, then streams join them up, then loose rock slides.
rain = add("HydraulicParticle", 2, 1, {"input": (blend, "output")}, Particle_Density=0.8, Ridge_Height=0.05, Ridge_Spatial_Frequency=60, Seed=4)
streams = add("HydraulicStreamLog", 3, 1, {"input": (rain, "output")}, Erosion_Strength=0.09)
slides = add("Thermal", 4, 1, {"input": (streams, "output")}, Slope=9, Duration=0.2)
sea = add("FloodingUniformLevel", 5, 2, {"input": (slides, "output")}, Elevation=0.15)
rivers = add("RiverNetwork", 6, 1, {"elevation": (slides, "output"), "water_depth": (sea, "water_depth")},
             River_Count=18, Tributaries=0.75, River_Width=0.0032, River_Depth=0.0045, Valley_Ratio=5, Meander=1, Lake_Count=9, Lake_Size=0.03, Seed=6)
biomes = add("BiomeMap", 7, 1, {"elevation": (rivers, "elevation"), "water_depth": (rivers, "water_depth")},
             Temperature=0.80, Height_Cooling=0.95, Colder_North=0.30, Moisture=0.41, Border_Wander=0.8, Beach_Width=0.004)
layers = add("LayerWeights", 8, 1, {"elevation": (rivers, "elevation"), "water_depth": (rivers, "water_depth"), "biomes": (biomes, "biomes")},
             Rock_Slope=7, Snow_Line=0.68, Sand_Width=0.004)
add("Preview", 9, 1, {"elevation": (rivers, "elevation"), "water_depth": (rivers, "water_depth"), "texture": (layers, "texture")})
exports = {
    "height": (rivers, "elevation"), "water": (rivers, "water_depth"), "rivers": (rivers, "river_mask"), "lakes": (rivers, "lake_mask"),
    "biomes": (biomes, "biomes"), "moisture": (biomes, "moisture"), "temperature": (biomes, "temperature"),
    "flow": (streams, "flow_map"), "deposits": (streams, "deposition"),
}
for i, (name, source) in enumerate(exports.items()):
    add("ExportHeightmap", 9 + i % 2, 2 + i // 2, {"input": source}, File=f"{out}/{name}.png", File_Format=0,
        Auto_Export_on_Node_Update=False, Add_Project_Name_as_Prefix=False)

text = f"world = {SIZE_KM} {HEIGHT_M} {HEIGHT_M / SIZE_KM / 1000}\n[[Main Terrain]]\nastra-nodegraph/1\n"
text += json.dumps({"nodes": nodes, "links": links, "groups": [], "comments": []}, separators=(",", ":")) + "\n"
for i, lines in enumerate(settings):
    text += f"[{i}]\n" + "".join(line + "\n" for line in lines)
open(f"{out}/kita.astra", "w").write(text)
