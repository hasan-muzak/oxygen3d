#!/usr/bin/env python3
"""Turns models of an unpacked Unity package into what the engine loads.

    models.py SET.json UNPACKED_FOLDER OUT_FOLDER

SET.json lists prefabs under "models"; see assets/models/forest.json. The rest of
it says where they stand, which only the engine reads. UNPACKED_FOLDER comes from
unitypackage.py and needs the endings prefab, mat, asset, fbx, tga and png.
Writes to OUT_FOLDER:

    mesh.bin     vertices of 32 bytes, then triangles of 32-bit indices
    colors.bc3   square pictures with all their smaller copies, one after the other:
                 square root of the linear colour; alpha is the outline of leaves,
                 or for solid things how much of the second picture shows
    details.bc3  the same for occlusion, normal y, roughness and normal x
    models.json  what lies where

Models end up in metres, y up, with counter-clockwise triangles.
"""
import json
import os
import re
import struct
import sys
import zlib
from concurrent.futures import ThreadPoolExecutor

import cv2
import numpy as np

SIZE = 2048  # of every picture; matches MODEL_TEXTURE in engine/render/models.odin


# ------------------------------------------------------------------- meshes

class Mesh:
    """position (n,3), normal (n,3), uv and second uv (n,2), and per material (k,3)
    indices and the material's name, if the file knows it"""

    def __init__(self, position, normal, uv, uv2, parts, names=None):
        self.position, self.normal, self.uv, self.uv2, self.parts = position, normal, uv, uv2, parts
        self.names = names or [""] * len(parts or [])


FORMATS = {0: ("<f4", 1), 1: ("<f2", 1), 2: ("u1", 255), 3: ("i1", 127), 4: ("<u2", 65535), 5: ("<i2", 32767)}


def read_asset(path):
    """A mesh that Unity saved as text."""
    text = open(path).read()

    def field(name):
        return re.search(r"\b" + name + r": *(.*)", text).group(1)

    count = int(field("m_VertexCount"))
    data = np.frombuffer(bytes.fromhex(field("_typelessdata")), np.uint8)
    found = re.findall(r"- stream: (\d+)\s+offset: (\d+)\s+format: (\d+)\s+dimension: (\d+)", text)
    channels = [(int(s), int(o), int(f), int(d) & 15) for s, o, f, d in found]
    strides = {}
    for stream, offset, kind, width in channels:
        if width:
            size = np.dtype(FORMATS[kind][0]).itemsize
            strides[stream] = max(strides.get(stream, 0), offset + size * width)
    starts, at = {}, 0
    for stream in sorted(strides):
        starts[stream] = at
        at += (strides[stream] * count + 15) // 16 * 16

    def channel(i):
        stream, offset, kind, width = channels[i]
        if not width:
            return None
        form, most = FORMATS[kind]
        size = np.dtype(form).itemsize * width
        view = np.lib.stride_tricks.as_strided(data[starts[stream] + offset:], (count, size), (strides[stream], 1))
        return np.ascontiguousarray(view).view(form).astype(np.float32) / most

    index = np.frombuffer(bytes.fromhex(field("m_IndexBuffer")), "<u4" if int(field("m_IndexFormat")) else "<u2")
    parts = []
    for first, size, kind, base in re.findall(r"firstByte: (\d+)\s+indexCount: (\d+)\s+topology: (\d+)\s+baseVertex: (\d+)", text):
        at = int(first) // index.itemsize
        # Unity counts x the other way, which turns the triangles around.
        parts.append(index[at:at + int(size)].astype(np.int64).reshape(-1, 3)[:, ::-1] + int(base))
    turn = np.array([-1, 1, 1], np.float32)
    uv = channel(4)
    uv2 = channel(6)
    return Mesh(channel(0) * turn, channel(1) * turn, uv, uv if uv2 is None else uv2, parts)


def read_fbx_nodes(path):
    data = open(path, "rb").read()
    if data[:18] != b"Kaydara FBX Binary":
        raise SystemExit(f"{path} is no binary FBX")
    wide = struct.unpack_from("<I", data, 23)[0] >= 7500
    head, form = (24, "<QQQ") if wide else (12, "<III")
    arrays = {"f": "<f4", "d": "<f8", "i": "<i4", "l": "<i8", "b": "u1", "c": "u1"}
    single = {"Y": "<h", "C": "<?", "I": "<i", "F": "<f", "D": "<d", "L": "<q"}

    def node(at):
        end, count, _ = struct.unpack_from(form, data, at)
        at += head
        name = data[at + 1:at + 1 + data[at]].decode()
        at += 1 + data[at]
        if end == 0:
            return None, at
        values = []
        for _ in range(count):
            kind = chr(data[at])
            at += 1
            if kind in single:
                values.append(struct.unpack_from(single[kind], data, at)[0])
                at += struct.calcsize(single[kind])
            elif kind in "SR":
                size = struct.unpack_from("<I", data, at)[0]
                values.append(data[at + 4:at + 4 + size])
                at += 4 + size
            else:
                _, packed, size = struct.unpack_from("<III", data, at)
                raw = data[at + 12:at + 12 + size]
                values.append(np.frombuffer(zlib.decompress(raw) if packed else raw, arrays[kind]))
                at += 12 + size
        inner = []
        while at < end:
            child, at = node(at)
            if child is None:
                break
            inner.append(child)
        return (name, values, inner), end

    out, at = [], 27
    while at < len(data) - 160:
        one, at = node(at)
        if one is None:
            break
        out.append(one)
    return out


def child(node, name):
    return next((n for n in node[2] if n[0] == name), None)


def turn(degrees):
    x, y, z = np.radians(degrees)
    a = np.array([[1, 0, 0], [0, np.cos(x), -np.sin(x)], [0, np.sin(x), np.cos(x)]])
    b = np.array([[np.cos(y), 0, np.sin(y)], [0, 1, 0], [-np.sin(y), 0, np.cos(y)]])
    c = np.array([[np.cos(z), -np.sin(z), 0], [np.sin(z), np.cos(z), 0], [0, 0, 1]])
    return c @ b @ a


def read_fbx(path):
    """All meshes of a file by name."""
    nodes = read_fbx_nodes(path)
    unit = 1.0
    for q in child(next(n for n in nodes if n[0] == "GlobalSettings"), "Properties70")[2]:
        if q[1][0] == b"UnitScaleFactor":
            unit = q[1][4]
    objects = next(n for n in nodes if n[0] == "Objects")[2]
    links = [tuple(c[1][1:3]) for c in next(n for n in nodes if n[0] == "Connections")[2]]
    models = {n[1][0]: n for n in objects if n[0] == "Model"}
    materials = {n[1][0]: n[1][1].split(b"\0")[0].decode() for n in objects if n[0] == "Material"}
    out = {}
    for shape in (n for n in objects if n[0] == "Geometry" and child(n, "Vertices")):
        owner = next((b for a, b in links if a == shape[1][0] and b in models), None)
        if owner is None:
            continue
        name = models[owner][1][1].split(b"\0")[0].decode()
        place = {}
        properties = child(models[owner], "Properties70")
        for q in properties[2] if properties else []:
            place[q[1][0].decode()] = q[1][4:7]
        spin = turn(place.get("PreRotation", (0, 0, 0))) @ turn(place.get("Lcl Rotation", (0, 0, 0)))
        bend = spin @ np.diag(place.get("Lcl Scaling", (1, 1, 1)))
        inner = turn(place.get("GeometricRotation", (0, 0, 0))) @ np.diag(place.get("GeometricScaling", (1, 1, 1)))
        whole = bend @ inner
        shift = np.array(place.get("Lcl Translation", (0, 0, 0))) + bend @ np.array(place.get("GeometricTranslation", (0, 0, 0)))
        points = child(shape, "Vertices")[1][0].reshape(-1, 3) @ whole.T + shift
        corners = child(shape, "PolygonVertexIndex")[1][0]
        point = np.where(corners < 0, ~corners, corners)

        def layer(node, values, indices, width):
            value = child(node, values)[1][0].reshape(-1, width)
            pick = child(node, indices)
            by = child(node, "MappingInformationType")[1][0]
            base = np.arange(len(point)) if by == b"ByPolygonVertex" else point
            return value[pick[1][0][base] if pick else base]

        normal = layer(child(shape, "LayerElementNormal"), "Normals", "NormalsIndex", 3) @ np.linalg.inv(whole)
        uvs = [layer(n, "UV", "UVIndex", 2) for n in shape[2] if n[0] == "LayerElementUV"]
        # Polygons end with a negative index; cut them into fans.
        ends = np.flatnonzero(corners < 0)
        starts = np.concatenate([[0], ends[:-1] + 1])
        kinds = child(shape, "LayerElementMaterial")
        kinds = child(kinds, "Materials")[1][0] if kinds else np.zeros(1, int)
        if len(kinds) != len(ends):
            kinds = np.repeat(kinds[:1], len(ends))
        triangles, owners = [], []
        for k in range(1, int((ends - starts).max())):
            has = starts + k + 1 <= ends
            triangles.append(np.stack([starts[has], starts[has] + k, starts[has] + k + 1], 1))
            owners.append(kinds[has])
        triangles, owners = np.concatenate(triangles), np.concatenate(owners)
        normal = normal / np.maximum(np.linalg.norm(normal, axis=1, keepdims=True), 1e-9)
        full = np.concatenate([points[point] * unit * 0.01, normal, uvs[0], uvs[2] if len(uvs) > 2 else uvs[0]], 1).astype(np.float32)
        unique, back = np.unique(full, axis=0, return_inverse=True)
        back = back.reshape(-1)
        parts = [back[triangles[owners == k]] for k in np.unique(owners)]
        known = [materials[a] for a, b in links if a in materials and b == owner]
        names = [known[k] if k < len(known) else "" for k in np.unique(owners)]
        out[name] = Mesh(unique[:, :3], unique[:, 3:6], unique[:, 6:8], unique[:, 8:10], parts, names)
    return out


# ----------------------------------------------------------------- pictures

def read_tga(path):
    data = np.fromfile(path, np.uint8)
    skip, kind, width, height = int(data[0]), int(data[2]), int(data[12]) | int(data[13]) << 8, int(data[14]) | int(data[15]) << 8
    size, count = int(data[16]) // 8, width * height
    if kind not in (2, 3, 10, 11) or data[1] or size not in (1, 3, 4) or not count:
        return None
    data = data[18 + skip:]
    if kind > 8:
        raw, out, at, done = data, np.zeros((count, size), np.uint8), 0, 0
        while done < count:
            run = min((int(raw[at]) & 127) + 1, count - done)
            if raw[at] & 128:
                out[done:done + run] = raw[at + 1:at + 1 + size]
                at += 1 + size
            else:
                out[done:done + run] = raw[at + 1:at + 1 + run * size].reshape(run, size)
                at += 1 + run * size
            done += run
        data = out
    picture = data.reshape(-1)[:count * size].reshape(height, width, size)
    return picture if int(np.fromfile(path, np.uint8, 18)[17]) & 32 else picture[::-1]


def read_picture(path):
    picture = read_tga(path) if path.lower().endswith(".tga") else cv2.imread(path, cv2.IMREAD_UNCHANGED)
    if picture is None:
        raise SystemExit(f"cannot read {path}")
    if picture.dtype == np.uint16:
        picture = (picture // 257).astype(np.uint8)
    if picture.ndim == 2 or picture.shape[2] == 1:
        picture = picture.reshape(*picture.shape[:2], 1).repeat(3, 2)
    order = [2, 1, 0, 3][:picture.shape[2]]
    return picture[:, :, order].astype(np.float32) / 255


def fit(picture, size):
    if picture.shape[:2] == (size, size):
        return picture
    smaller = picture.shape[0] >= size and picture.shape[1] >= size
    return cv2.resize(picture, (size, size), interpolation=cv2.INTER_AREA if smaller else cv2.INTER_LINEAR)


def half(a):
    return (a[0::2, 0::2] + a[1::2, 0::2] + a[0::2, 1::2] + a[1::2, 1::2]) / 4


def outline_steps(color, alpha, cutoff):
    """Smaller copies of leaves. Their colour never mixes with what lies between
    them, and as much of the picture stays above the cutoff in every copy."""
    steps = [(color * alpha[..., None], alpha)]
    while steps[-1][1].shape[0] > 1:
        steps.append((half(steps[-1][0]), half(steps[-1][1])))
    filled = [None] * len(steps)
    c, a = steps[-1]
    filled[-1] = c / np.maximum(a, 1e-4)[..., None]
    for i in range(len(steps) - 2, -1, -1):
        c, a = steps[i]
        around = filled[i + 1].repeat(2, 0).repeat(2, 1)
        filled[i] = c + around * (1 - a)[..., None]
    share = (alpha > cutoff).mean()
    out = []
    for i, (_, a) in enumerate(steps):
        if i and a.size >= 16:
            limit = np.quantile(a, 1 - share)
            a = np.clip(a * (cutoff / max(limit, 1e-3)), 0, 1)
        out.append(np.dstack([filled[i], a]))
    return out


def plain_steps(picture):
    steps = [picture]
    while steps[-1].shape[0] > 1:
        steps.append(half(steps[-1]))
    return steps


def bc3(picture):
    """16 bytes for every 4 x 4 pixels: 8 for alpha, 8 for the colour."""
    size = picture.shape[0]
    if size < 4:
        picture = picture.repeat(4 // size, 0).repeat(4 // size, 1)
        size = 4
    n = (size // 4) ** 2
    block = picture.reshape(size // 4, 4, size // 4, 4, 4).transpose(0, 2, 1, 3, 4).reshape(n, 16, 4)
    out = np.zeros((n, 16), np.uint8)

    alpha = block[:, :, 3] * 255
    high, low = np.ceil(alpha.max(1)).clip(0, 255), np.floor(alpha.min(1)).clip(0, 255)
    flat = high <= low
    step = np.rint((high[:, None] - alpha) / np.maximum(high - low, 1)[:, None] * 7).astype(np.int64).clip(0, 7)
    # 0 is the high end, 1 the low one, 2 to 7 lie between them.
    code = np.array([0, 2, 3, 4, 5, 6, 7, 1])[step]
    code[flat] = 0
    bits = (code << (3 * np.arange(16))).sum(1)
    out[:, 0], out[:, 1] = high, low
    for i in range(6):
        out[:, 2 + i] = bits >> (8 * i) & 255

    color = block[:, :, :3]
    top, bottom = color.max(1), color.min(1)
    middle = (top + bottom) / 2
    off = color - middle[:, None]
    # The box around the colours has four diagonals; take the one they follow.
    widest = np.argmax(top - bottom, 1)
    lead = np.take_along_axis(off, widest[:, None, None].repeat(16, 1), 2)
    sign = np.where((off * lead).sum(1) < 0, -1.0, 1.0)
    reach = (top - bottom) / 2 * (15 / 16) * sign
    levels = np.array([31, 63, 31])

    def pack(c):
        q = np.rint(c.clip(0, 1) * levels).astype(np.int64)
        return q, q[:, 0] << 11 | q[:, 1] << 5 | q[:, 2]

    qa, a = pack(middle + reach)
    qb, b = pack(middle - reach)
    swap = a < b
    a, b = np.where(swap, b, a), np.where(swap, a, b)
    qa, qb = np.where(swap[:, None], qb, qa) / levels, np.where(swap[:, None], qa, qb) / levels
    way = qb - qa
    along = ((color - qa[:, None]) * way[:, None]).sum(2) / np.maximum((way * way).sum(1), 1e-9)[:, None]
    code = np.array([0, 2, 3, 1])[np.rint(along * 3).astype(np.int64).clip(0, 3)]
    code[a == b] = 0
    bits = (code << (2 * np.arange(16))).sum(1)
    for i in range(2):
        out[:, 8 + i], out[:, 10 + i] = a >> (8 * i) & 255, b >> (8 * i) & 255
    for i in range(4):
        out[:, 12 + i] = bits >> (8 * i) & 255
    return out.tobytes()


def linear(srgb):
    return np.where(srgb <= 0.04045, srgb / 12.92, ((srgb + 0.055) / 1.055) ** 2.4)


class Package:
    def __init__(self, folder):
        self.folder = folder
        self.ids = json.load(open(os.path.join(folder, "ids.json")))
        self.by_name = {}
        for name in self.ids.values():
            self.by_name.setdefault(os.path.basename(name).lower(), name)

    def path(self, name):
        return os.path.join(self.folder, name)

    def material(self, key):
        text = open(self.path(self.ids[key])).read()
        pictures = dict(re.findall(r"- (_\w+):\s+m_Texture: \{fileID: \d+, guid: (\w+)", text))
        numbers = {k: float(v) for k, v in re.findall(r"- (_\w+): (-?[\d.e-]+)\n", text)}
        tint = re.search(r"- _Color: \{r: ([\d.]+), g: ([\d.]+), b: ([\d.]+)", text)

        def first(*names):
            return next((self.path(self.ids[pictures[n]]) for n in names if pictures.get(n) in self.ids), None)

        masks = "_MetalicRAOGSmothnessA", "_AmbientOcclusionGSmoothnessA", "_MetalicRAmbientOcclusionGSmoothnessA", "_MaskMap"
        second = first("_DetailAlbedoMap") if numbers.get("_DetalUseUV3") else None
        return {
            "color": first("_MainTex", "_BaseColorMap"), "normal": first("_BumpMap", "_NormalMap"), "mask": first(*masks),
            "cutoff": numbers.get("_Cutoff", 0.5) if "_ALPHATEST_ON" in text or "TransparentCutout" in text else 0,
            "tint": tuple(map(float, tint.groups())) if tint else (1, 1, 1),
            "second": second and (second, first("_DetailNormalMap"), first("_DetailMetalicRAOGSmothnessA")),
            "share": first("_DetailMask") if second else None,
        }


def picture_steps(m, size):
    """Every size of the two pictures of a material."""
    color = read_picture(m["color"])
    alpha = fit(color, size)[..., 3] if color.shape[2] == 4 else np.ones((size, size), np.float32)
    light = fit(linear(color[..., :3]), size) * np.array(m["tint"], np.float32)
    normal = fit(read_picture(m["normal"])[..., :3], size) * 2 - 1 if m["normal"] else np.zeros((size, size, 3), np.float32) + [0, 0, 1]
    mask = read_picture(m["mask"]) if m["mask"] else None
    shade = fit(mask[..., 1], size) if mask is not None else np.ones((size, size), np.float32)
    rough = 1 - fit(mask[..., 3], size) if mask is not None and mask.shape[2] == 4 else np.full((size, size), 0.8, np.float32)
    if m["cutoff"]:
        colors = outline_steps(light, alpha, m["cutoff"])
    else:
        share = fit(read_picture(m["share"])[..., 0], size) if m["share"] else np.zeros((size, size), np.float32)
        colors = plain_steps(np.dstack([light, share]))
    colors = [np.dstack([np.sqrt(c[..., :3].clip(0, 1)), c[..., 3]]) for c in colors]
    details = plain_steps(np.dstack([shade, normal[..., 1] * 0.5 + 0.5, rough, normal[..., 0] * 0.5 + 0.5]))
    return colors, details


# ------------------------------------------------------------------- prefabs

def read_prefab(package, name):
    """The levels of detail of a prefab: meshes and the ids of their materials."""
    text = open(package.path(package.by_name[name.lower() + ".prefab"])).read()
    blocks = {}
    for kind, key, body in re.findall(r"--- !u!(\d+) &(-?\d+)[^\n]*\n(.*?)(?=--- !u!|\Z)", text, re.S):
        blocks.setdefault(kind, {})[key] = body

    def of(body):
        return re.search(r"m_GameObject: \{fileID: (-?\d+)", body).group(1)

    if any("m_Name:" not in b for b in blocks.get("1", {"": ""}).values()):
        raise SystemExit(f"{name} is a variant of another prefab; name that one instead")
    names = {k: re.search(r"m_Name: (.*)", b).group(1).strip() for k, b in blocks["1"].items()}
    filters = {of(b): re.search(r"m_Mesh: \{fileID: (-?\d+), guid: (\w+)", b) for b in blocks.get("33", {}).values()}
    places = {of(b): b for b in blocks["4"].values()}
    renderers = blocks.get("23", {})
    heights, levels = [], []
    if "205" in blocks:
        group = next(iter(blocks["205"].values()))
        for one in re.split(r"- screenRelativeHeight: ", group)[1:]:
            heights.append(float(re.match(r"[\d.]+", one).group(0)))
            levels.append([k for k in re.findall(r"renderer: \{fileID: (-?\d+)\}", one) if k in renderers])
    else:
        heights, levels = [0.01], [list(renderers)]
    out = []
    for height, level in zip(heights, levels):
        meshes = []
        for key in level:
            thing = of(renderers[key])
            if not filters.get(thing):
                continue
            source = package.path(package.ids[filters[thing].group(2)])
            if source.lower().endswith(".fbx"):
                found = read_fbx(source)
                mesh = found.get(names[thing]) or found[sorted(found)[0]]
            else:
                mesh = read_asset(source)
            numbers = {}
            for what in ("m_LocalPosition", "m_LocalScale"):
                numbers[what] = [float(v) for v in re.findall(r"[xyz]: (-?[\d.e-]+)", re.search(what + r": (.*)", places[thing]).group(1))]
            x, y, z = numbers["m_LocalPosition"]
            mesh.position = (mesh.position * np.array(numbers["m_LocalScale"]) + np.array([-x, y, z])).astype(np.float32)
            meshes.append((mesh, re.findall(r"- \{fileID: 2100000, guid: (\w+)", renderers[key])))
        if meshes:
            out.append((height, meshes))
    return out


def pack_vertices(mesh, uv, uv2):
    n = mesh.normal / np.maximum(np.abs(mesh.normal).sum(1, keepdims=True), 1e-9)
    # An octahedron unfolded into a square.
    flat = n[:, [0, 2]]
    fold = (1 - np.abs(flat[:, ::-1])) * np.where(flat >= 0, 1, -1)
    flat = np.where(n[:, 1:2] < 0, fold, flat)
    out = np.zeros(len(n), np.dtype([("p", "<f4", 3), ("n", "<i2", 2), ("uv", "<f4", 2), ("uv2", "<f4", 2)]))
    out["p"], out["n"] = mesh.position, np.rint(flat.clip(-1, 1) * 32767)
    out["uv"], out["uv2"] = uv, uv2
    return out.tobytes()


def main(set_file, folder, out_folder):
    package = Package(folder)
    wanted = json.load(open(set_file))
    layers, materials, small = [], {}, []  # pictures; (id) -> material; crosses that share a picture

    def material(key, far):
        if key in materials:
            return materials[key]
        m = package.material(key)
        if far:
            # Pictures of whole trees are small: four of them share one.
            cell = len(small) % 4
            if cell == 0:
                layers.append([])
                small.append(len(layers) - 1)
            else:
                small.append(small[-1])
            layers[small[-1]].append(m)
            result = {"layer": small[-1], "second": -1, "cutoff": m["cutoff"], "cell": (cell % 2, cell // 2)}
        else:
            layers.append([m])
            result = {"layer": len(layers) - 1, "second": -1, "cutoff": m["cutoff"], "cell": None}
            if m["second"]:
                bark = m["second"]
                if bark not in materials:
                    layers.append([{"color": bark[0], "normal": bark[1], "mask": bark[2], "cutoff": 0, "tint": m["tint"], "share": None}])
                    materials[bark] = len(layers) - 1
                result["second"] = materials[bark]
        materials[key] = result
        return result

    vertices, indices, models = [], [], []
    count = first = 0
    for plant in wanted["models"]:
        levels, top, wide = [], 0.0, 0.0
        for height, meshes in read_prefab(package, plant["prefab"]):
            parts = []
            for mesh, keys in meshes:
                far = any("cross" in package.ids.get(k, "").lower() for k in keys)
                top = max(top, float(mesh.position[:, 1].max()))
                wide = max(wide, float(np.linalg.norm(mesh.position[:, [0, 2]], axis=1).max()))
                by_name = {os.path.basename(package.ids.get(k, ""))[:-4]: k for k in keys}
                for part, key, name in zip(mesh.parts, keys, mesh.names):
                    # Unity sorts the materials of an FBX in its own way.
                    key = by_name.get(name, key)
                    m = material(key, far)
                    used, back = np.unique(part, return_inverse=True)
                    uv = mesh.uv[used] * [1, -1] + [0, 1]
                    if m["cell"]:
                        uv = (uv + m["cell"]) / 2
                    piece = Mesh(mesh.position[used], mesh.normal[used], None, None, None)
                    vertices.append(pack_vertices(piece, uv, mesh.uv2[used] * [1, -1]))
                    indices.append((back.reshape(-1) + count).astype("<u4").tobytes())
                    parts.append({"first": first, "count": int(part.size), "layer": m["layer"], "second": m["second"], "cutoff": round(m["cutoff"], 3)})
                    count += len(used)
                    first += int(part.size)
            levels.append({"height": height, "parts": parts})
        models.append({"name": plant["name"], "height": round(top, 3), "width": round(wide, 3), "levels": levels})
        print(f"{plant['name']}: {top:.1f} m high, triangles " + " ".join(str(sum(p['count'] for p in l['parts']) // 3) for l in levels), flush=True)

    os.makedirs(out_folder, exist_ok=True)

    def encode(layer):
        if len(layer) == 1:
            colors, details = picture_steps(layer[0], SIZE)
        else:
            quarter = [picture_steps(m, SIZE // 2) for m in layer]
            colors, details = [], []
            for kind, out in ((0, colors), (1, details)):
                for i in range(len(quarter[0][0])):
                    size = quarter[0][kind][i].shape[0]
                    whole = np.zeros((size * 2, size * 2, 4), np.float32)
                    for k, q in enumerate(quarter):
                        whole[k // 2 * size:(k // 2 + 1) * size, k % 2 * size:(k % 2 + 1) * size] = q[kind][i]
                    out.append(whole)
                out.append(half(out[-1]))
        return b"".join(map(bc3, colors)), b"".join(map(bc3, details))

    # numpy lets go of the interpreter for most of this.
    with ThreadPoolExecutor(3) as pool, open(os.path.join(out_folder, "colors.bc3"), "wb") as a, open(os.path.join(out_folder, "details.bc3"), "wb") as b:
        for colors, details in pool.map(encode, layers):
            a.write(colors)
            b.write(details)
    with open(os.path.join(out_folder, "mesh.bin"), "wb") as out:
        out.write(b"".join(vertices))
        out.write(b"".join(indices))
    with open(os.path.join(out_folder, "models.json"), "w") as out:
        json.dump({"size": SIZE, "layers": len(layers), "vertices": count, "indices": first, "models": models}, out, indent=1)
    print(f"{len(models)} models, {count} vertices, {first // 3} triangles, {len(layers)} pictures of {SIZE} x {SIZE}")


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    main(*sys.argv[1:])
