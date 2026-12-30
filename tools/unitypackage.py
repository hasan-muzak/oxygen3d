#!/usr/bin/env python3
"""Unpacks a .unitypackage: a tar archive with one folder per asset, named by its
id, which holds the file ("asset"), its import settings ("asset.meta") and its
place in the project ("pathname").

    unitypackage.py PACKAGE.unitypackage OUT_FOLDER [ENDING ...]

Only files with the given endings are written, such as fbx tga png mat; all of
them without. OUT_FOLDER/ids.json maps every id to its file, because materials
and prefabs name their textures and models by id.
"""
import gzip
import json
import os
import shutil
import sys
import tarfile


def inside(folder, name):
    """Where `name` lies in `folder`; None when it would leave it."""
    parts = [p for p in name.replace("\\", "/").split("/") if p not in ("", ".")]
    if not parts or ".." in parts or ":" in parts[0]:
        return None
    return os.path.join(folder, *parts)


def unpack(package, folder, endings=()):
    endings = {e.lower().lstrip(".") for e in endings}
    waiting = os.path.join(folder, ".unpacking")
    os.makedirs(waiting, exist_ok=True)
    ids = {}
    # tarfile alone stumbles over the notes that the store writes into the head of its packages.
    with gzip.open(package) as plain, tarfile.open(fileobj=plain, mode="r|") as archive:
        # The name may come after the file, so files wait under their id.
        for member in archive:
            parts = member.name.lstrip("./").split("/")
            if len(parts) != 2 or not member.isfile() or not parts[0].isalnum():
                continue
            key, part = parts
            if part == "pathname":
                name = archive.extractfile(member).read().decode("utf-8", "replace").split("\n")[0]
                ids[key] = name
            if part not in ("asset", "asset.meta"):
                continue
            name = ids.get(key)
            if name and endings and name.rsplit(".", 1)[-1].lower() not in endings:
                continue
            with open(os.path.join(waiting, key + part[5:]), "wb") as out:
                shutil.copyfileobj(archive.extractfile(member), out, 1 << 20)
    written = {}
    for key, name in ids.items():
        target = inside(folder, name)
        for part in ("", ".meta"):
            source = os.path.join(waiting, key + part)
            if not os.path.exists(source):
                continue
            if target is None or endings and name.rsplit(".", 1)[-1].lower() not in endings:
                os.remove(source)
                continue
            os.makedirs(os.path.dirname(target), exist_ok=True)
            os.replace(source, target + part)
            if part == "":
                written[key] = os.path.relpath(target, folder)
    shutil.rmtree(waiting)
    with open(os.path.join(folder, "ids.json"), "w") as out:
        json.dump(written, out, indent=1, sort_keys=True)
    return written


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    done = unpack(sys.argv[1], sys.argv[2], sys.argv[3:])
    print(f"{len(done)} files in {sys.argv[2]}")
