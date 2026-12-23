#!/usr/bin/env python3
"""Stage, flip and roll back the mutable launcher files on the CDN host.

launcher/*-current, tibiametadata.json and the /download archives are what
installed launchers update from, so they go live with latest/, not when the
bundle job uploads them. Runs on the host (sync-cdn.sh pipes it over ssh).

  stage <root> <id>     next-launcher/ holds the uploaded files minus the .lzma
                        payloads: hardlink those from content/<packedhash>, check
                        every record, stamp <id>. Touches nothing live.
  flip <root> <id>      swap next-launcher/ into html/launcher/; what it replaces
                        goes to previous-launcher/. Safe to run again.
  rollback <root>       swap previous-launcher/ back; the files it replaces return
                        to next-launcher/, so the same release can flip again.

<root> holds html/, next-launcher/, previous-launcher/ and launcher-id (what is live).
"""
from __future__ import annotations

import json
import os
import shutil
import sys
from pathlib import Path

ID = ".id"
# assets-current with only its lists: the bundle found the assets unchanged, so
# the host keeps the packed files and only the lists move.
LISTS_ONLY = ".lists-only"
ASSET_LISTS = ("assets.json", "assets-macos.json", "assets.json.sha256")


def read(path: Path) -> str:
    return path.read_text().strip() if path.is_file() else ""


def remove(path: Path) -> None:
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    else:
        path.unlink(missing_ok=True)


def move(src: Path, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    os.rename(src, dest)


def entries(tree: Path) -> list[str]:
    """What one swap moves, relative to the launcher directory. tibiametadata.json
    names the packages, so it goes last."""
    names: list[str] = []
    for child in sorted(tree.iterdir()):
        if child.name == ID:
            continue
        if (child / LISTS_ONLY).is_file():
            names += [f"{child.name}/{name}" for name in ASSET_LISTS if (child / name).is_file()]
        else:
            names.append(child.name)
    return sorted(names, key=lambda name: name == "tibiametadata.json")


def stage(root: Path, ident: str) -> None:
    html, nxt = root / "html", root / "next-launcher"
    (html / "launcher").mkdir(parents=True, exist_ok=True)
    if nxt.stat().st_dev != (html / "launcher").stat().st_dev:
        sys.exit(f"[cdn-launcher] {nxt} and html/launcher are on different filesystems — cannot swap")
    linked = 0
    for tree in sorted(p for p in nxt.iterdir() if p.is_dir()):
        # Lists only: the files are already in the live assets-current.
        have = html / "launcher" / tree.name if (tree / LISTS_ONLY).is_file() else tree
        for name in ("package.json", "assets.json", "assets-macos.json"):
            if not (tree / name).is_file():
                continue
            for rec in json.loads((tree / name).read_text(encoding="utf-8"))["files"]:
                path = have / rec["url"]
                if not path.exists() and have is tree:
                    digest = rec["packedhash"]
                    blob = html / "content" / digest[:2] / digest
                    if not blob.is_file():
                        sys.exit(f"[cdn-launcher] {tree.name}/{rec['url']}: content/{digest} is not on the host")
                    path.parent.mkdir(parents=True, exist_ok=True)
                    os.link(blob, path)
                    linked += 1
                if not path.is_file() or path.stat().st_size != rec["packedsize"]:
                    sys.exit(f"[cdn-launcher] {tree.name}/{rec['url']} is missing or not {rec['packedsize']} bytes")
    # Readable by nginx whatever the CI umask was.
    for path in [nxt, *nxt.rglob("*")]:
        path.chmod(0o755 if path.is_dir() else 0o644)
    (nxt / ID).write_text(ident + "\n")
    print(f"[cdn-launcher] staged {ident}: {', '.join(entries(nxt))} ({linked} payloads linked from content/)")


def flip(root: Path, ident: str) -> None:
    live, nxt, prev = root / "html/launcher", root / "next-launcher", root / "previous-launcher"
    if read(root / "launcher-id") == ident:
        print(f"[cdn-launcher] {ident} is already live")
        return
    if read(nxt / ID) != ident:
        sys.exit(f"[cdn-launcher] {ident} is not staged (next-launcher has {read(nxt / ID) or 'nothing'})")
    # sync-cdn.sh drops the snapshot of an earlier run before this. One that is here
    # belongs to this run (interrupted, or flipped twice): keep what it saved first.
    if not (prev / ID).is_file():
        prev.mkdir(parents=True, exist_ok=True)
        (prev / ".replaced-id").write_text(read(root / "launcher-id") + "\n")
    (prev / ID).write_text(ident + "\n")
    names = entries(nxt)
    for name in names:
        if (live / name).exists():
            if (prev / name).exists():
                remove(live / name)
            else:
                move(live / name, prev / name)
        move(nxt / name, live / name)
    (root / "launcher-id").write_text(ident + "\n")
    remove(nxt)
    print(f"[cdn-launcher] live: {ident} ({', '.join(names)})")


def rollback(root: Path) -> None:
    live, nxt, prev = root / "html/launcher", root / "next-launcher", root / "previous-launcher"
    ident = read(prev / ID)
    if not ident:
        print("[cdn-launcher] nothing to roll back")
        return
    # Per file inside assets-current when only its lists moved, else per entry.
    names: list[str] = []
    for child in sorted(prev.iterdir()):
        if child.name in (ID, ".replaced-id"):
            continue
        only_lists = child.name == "assets-current" and {p.name for p in child.iterdir()} <= set(ASSET_LISTS)
        names += [f"{child.name}/{p.name}" for p in sorted(child.iterdir())] if only_lists else [child.name]
    # An interrupted flip left the rest of the release staged: add to it.
    for name in names:
        if (live / name).exists():
            remove(nxt / name)
            move(live / name, nxt / name)
        move(prev / name, live / name)
        if name.startswith("assets-current/"):
            (nxt / "assets-current" / LISTS_ONLY).touch()
    nxt.mkdir(exist_ok=True)
    (nxt / ID).write_text(ident + "\n")
    (root / "launcher-id").write_text(read(prev / ".replaced-id") + "\n")
    remove(prev)
    print(f"[cdn-launcher] rolled back {ident} ({', '.join(names)})")


if __name__ == "__main__":
    command, base, *rest = sys.argv[1:]
    {"stage": stage, "flip": flip, "rollback": rollback}[command](Path(base), *rest)
