#!/usr/bin/env python3
"""Build a portable, static Ghost Tag website from the same cards as the API."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "server/portal"
ASSETS = (
    "site.css", "chase.js", "portal.js", "chase.webp", "district.webp", "title.webp",
    "ghost.svg", "barlow.woff2", "qingke.woff2", "barlowcondensed-OFL.txt",
    "zcoolqingkehuangyou-OFL.txt",
)


def build():
    cards = (ROOT / "server/catalog.json").read_bytes()
    tasks = json.loads(cards)
    expected = {f"t{i:02}" for i in range(1, 53)}
    if len(tasks) != len(expected) or {t["id"] for t in tasks} != expected:
        raise ValueError("预设要求 52 张不重复的内置任务卡。")
    required = {"id", "title", "category", "prompt", "points"}
    if any(not required <= set(t) <= required | {"estimatedMinutes"} for t in tasks):
        raise ValueError("任务字段发生变化，发布前请确认哪些字段可公开。")
    files = {f"assets/{name}": (SOURCE / "assets" / name).read_bytes() for name in ASSETS}
    files["assets/catalog.js"] = b"window.GhostTagTasks = " + cards + b";\n"
    presets = (SOURCE / "presets.json").read_bytes()
    for preset in json.loads(presets):
        if set(preset) != {"version", "name", "durationMinutes", "ghostCount", "locationMode", "taskIds"}:
            raise ValueError("组局预设字段不符。")
        ids = preset["taskIds"]
        if len(ids) != len(set(ids)) or not set(ids) <= expected:
            raise ValueError("组局预设中存在未知或重复的任务。")
    files["assets/catalog.js"] += b"window.GhostTagPresets = " + presets + b";\n"
    html = (SOURCE / "index.html").read_bytes()
    for asset in ("site.css", "catalog.js", "portal.js", "chase.js"):
        name = f"assets/{asset}"
        version = sha256(files[name]).hexdigest()[:12]
        html = html.replace(f'"{name}"'.encode(), f'"{name}?v={version}"'.encode())
    files["index.html"] = html
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "build/ghost")
    parser.add_argument("--zip", type=Path, help="Also make a reusable ZIP under ghost/")
    args = parser.parse_args()
    files = build()
    for name, data in files.items():
        target = args.out / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    if args.zip:
        args.zip.parent.mkdir(parents=True, exist_ok=True)
        with ZipFile(args.zip, "w", compression=ZIP_DEFLATED) as archive:
            for name, data in sorted(files.items()):
                info = ZipInfo("ghost/" + name)
                info.external_attr = 0o100644 << 16
                archive.writestr(info, data, compress_type=ZIP_DEFLATED)
    for name, data in sorted(files.items()):
        print(f"{sha256(data).hexdigest()}  {name}")


if __name__ == "__main__":
    main()
