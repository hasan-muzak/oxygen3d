"""Downloads the ground textures: python3 assets/ground/fetch.py

All are CC0 (free for any use) from polyhaven.com. Any folder with color, normal
(OpenGL style), arm (occlusion, roughness, metal) and height as JPG or PNG works
as a layer; name it in material.json.
"""
import hashlib
import json
import os
import urllib.request
from concurrent.futures import ThreadPoolExecutor

LAYERS = {
    "meadow": "leafy_grass", "dry_grass": "aerial_grass_rock", "forest": "forest_leaves_02", "scree": "rocks_ground_06",
    "rock": "rock_face_03", "sand": "aerial_beach_01", "pebbles": "ganges_river_pebbles", "snow": "snow_02",
}
FILES = {"color": "Diffuse", "normal": "nor_gl", "arm": "arm", "height": "Displacement"}
here = os.path.dirname(os.path.abspath(__file__))


def get(url):
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "ground-textures/1.0"}), timeout=60) as r:
        return r.read()


def layer(item):
    folder, name = item
    files = json.loads(get(f"https://api.polyhaven.com/files/{name}"))
    os.makedirs(f"{here}/{folder}", exist_ok=True)
    for out, kind in FILES.items():
        path, source = f"{here}/{folder}/{out}.jpg", files[kind]["1k"]["jpg"]
        if os.path.exists(path):
            continue
        data = get(source["url"])
        if hashlib.md5(data).hexdigest() != source["md5"]:
            raise SystemExit(f"{source['url']} arrived damaged")
        with open(path, "wb") as f:
            f.write(data)
    return f"{folder}: {name}"


with ThreadPoolExecutor(4) as pool:
    for line in pool.map(layer, LAYERS.items()):
        print(line)
