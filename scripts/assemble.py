#!/usr/bin/env python3
"""Assemble the IdleOT CDN bundle tree from producer slices.

Inputs (directories extracted from images; any may be missing):
  --previous  prior CDN tip (usually host latest/ + releases/ only; blobs stay on host)
  --wasm      browser wasm slice    (client/<rev>/wasm/tibia.*, .qtclient/wasm.json)
  --desktop   qtclient-desktop slice (engine-<platform> + content-desktop lists)
  --assets    cdn-assets slice      (assets/{store,outfits,items}/*, content-things list, .qtclient/assets.json)
  --launcher  launcher slice        (launcher/<version>/*, .qtclient/launcher.json)

Output tree (every manifest URL is relative to the bundle root, except
launcher/latest.json — the Tauri updater needs absolute URLs, see --cdn-url):
  latest/client-version.json   live web revision (portal login needUpdate check)
  latest/desktop.json          launcher installers per platform (/download)
  launcher/latest.json         Tauri updater manifest (signed artifacts in launcher/<version>/)
  launcher/<version>/...       last --keep-launcher versions
  latest/update.json           fixed: sends pre-launcher installs to /download
  latest/sources.json          pointers + revision history (drives pruning)
  latest/release.json          v3 launcher / client-sync manifest (targets -> releases/<rev>/*.json)
  client/<rev>/wasm/...        last --keep-wasm revisions (targets.web.wasm)
  releases/<rev>/*.json        v3 file lists, last --keep-releases revisions (+ any still in latest)
  content/<aa>/<sha256>        blobs referenced by the kept releases/ lists
  packs/<aa>/<sha256>.zip      zip packs of those blobs (list "packs")
  assets/{store,outfits,items}/...
  healthz

v3 lists come from <slice>/.qtclient/v3/<name>.json (or .idleot/ for older
slices) with blobs in <slice>/content/
and packs in <slice>/packs/:
  content-desktop / content-web  -> targets.desktop / targets.web   {engine, content}
  engine-<platform>              -> targets.<platform>              {engine, files}
  content-things (assets slice)  -> targets.{desktop,web}.things    sprites, merged by client-sync
"""
from __future__ import annotations

import argparse
import json
import shutil
import sys
from pathlib import Path

# Installs from before the launcher poll this; a foreign engine makes them offer
# a reinstall from their download page (now the launcher). url/files are required.
RETIRED_UPDATE = {"schema": 1, "revision": "launcher", "engine": "launcher", "url": "launcher/", "files": {}}

def load_json(path: Path) -> dict | None:
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None


def write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2) + "\n")


def copy_tree(src: Path, dest: Path) -> None:
    if src.is_dir():
        shutil.copytree(src, dest, dirs_exist_ok=True)


def slice_dir(arg: str | None) -> Path | None:
    if not arg:
        return None
    p = Path(arg)
    return p if p.is_dir() and any(p.iterdir()) else None


def remember(history: list[str], rev: str | None, keep: int) -> list[str]:
    """Most-recent-first revision list capped at `keep`."""
    if rev:
        history = [rev] + [r for r in history if r != rev]
    return history[:keep]


def prune(root: Path, keep: list[str]) -> None:
    if not root.is_dir():
        return
    for child in root.iterdir():
        # CIP live tips (launcher-web-current, assets-current, …) are not history.
        if child.is_dir() and child.name.endswith("-current"):
            continue
        if child.is_dir() and child.name not in keep:
            print(f"[assemble] pruning {child}")
            shutil.rmtree(child)


THINGS_TARGETS = ("desktop", "web")


def blob(out: Path, digest: str) -> Path:
    return out / "content" / digest[:2] / digest


def pack(out: Path, digest: str) -> Path:
    return out / "packs" / digest[:2] / f"{digest}.zip"


def slice_meta(src: Path) -> Path:
    """A slice's metadata dir: `.qtclient/` (current qtclient publish tools),
    else `.idleot/` (slices built before the rename)."""
    current = src / ".qtclient"
    return current if current.is_dir() else src / ".idleot"


def import_v3(src: Path, out: Path, targets: dict) -> list[str]:
    """Copy a slice's v3 lists + blobs into the bundle and point targets at them; returns revisions."""
    lists = sorted((slice_meta(src) / "v3").glob("*.json"))
    if not lists:
        return []
    copy_tree(src / "content", out / "content")
    copy_tree(src / "packs", out / "packs")
    revisions: list[str] = []
    for path in lists:
        doc = json.loads(path.read_text())
        rev, name = doc["revision"], path.stem
        rel = f"releases/{rev}/{name}.json"
        write_json(out / rel, doc)
        if name == "content-things":
            print(f"[assemble] warning: {path} belongs in the assets slice", file=sys.stderr)
            continue
        if name.startswith("content-"):
            targets[name.removeprefix("content-")] = {"engine": doc["engine"], "content": rel}
        elif name.startswith("engine-"):
            targets[name.removeprefix("engine-")] = {"engine": doc["engine"], "files": rel}
        else:
            print(f"[assemble] warning: unknown v3 list {path.name}", file=sys.stderr)
            continue
        if rev not in revisions:
            revisions.append(rev)
    return revisions


def import_things(src: Path, out: Path) -> str | None:
    """Copy the assets slice's sprites list + blobs + packs; returns its releases/ path."""
    path = slice_meta(src) / "v3" / "content-things.json"
    doc = load_json(path)
    if doc is None:
        return None
    copy_tree(src / "content", out / "content")
    copy_tree(src / "packs", out / "packs")
    rel = f"releases/things-{doc['revision']}/content-things.json"
    write_json(out / rel, doc)
    return rel


def list_paths(target: dict) -> str:
    return target.get("content") or target.get("files") or ""


def target_lists(target: dict) -> list[str]:
    return [p for p in (list_paths(target), target.get("things")) if p]


def list_missing(out: Path, rel: str) -> int | None:
    """Blobs a list references that the bundle lacks (None: list unreadable)."""
    doc = load_json(out / rel)
    if doc is None:
        return None
    return sum(1 for f in doc.get("files", {}).values() if not blob(out, f["sha256"]).is_file())


def finish_v3(out: Path, release: dict, history: list[str]) -> None:
    """Drop broken targets, prune releases/ and content/, write latest/release.json."""
    targets = release["targets"]
    # When assets tip is unchanged, CI only pulls stamp JSON + content-things
    # list — sprite blobs stay on the CDN host volume. Do not treat those
    # missing workspace blobs as a reason to drop the whole web/desktop target
    # (that wiped wasm tips and tripped "refusing empty web tip").
    reuse_assets = (out / ".idleot" / "reuse-assets").is_file()
    for name, target in list(targets.items()):
        broken = []
        for rel in target_lists(target):
            if reuse_assets and Path(rel).name == "content-things.json":
                continue
            if list_missing(out, rel) != 0:
                broken.append(rel)
        wasm = target.get("wasm")
        if wasm and not (out / wasm / "tibia.js").is_file():
            broken.append(wasm)
        if broken:
            print(f"[assemble] warning: v3 target {name} incomplete ({', '.join(broken)}) — dropped",
                  file=sys.stderr)
            del targets[name]

    keep = set(history) | {rel.split("/")[1] for t in targets.values() for rel in target_lists(t)}
    prune(out / "releases", sorted(keep))

    blobs: set[str] = set()
    packs: set[str] = set()
    for path in (out / "releases").rglob("*.json") if (out / "releases").is_dir() else []:
        doc = json.loads(path.read_text())
        blobs.update(f["sha256"] for f in doc.get("files", {}).values())
        for p in doc.get("packs", []):
            packs.add(f"{p['sha256']}.zip")
            if not pack(out, p["sha256"]).is_file():
                # client-sync falls back to per-file blobs when a pack 404s.
                print(f"[assemble] warning: {path.relative_to(out)} pack {p['sha256']} missing", file=sys.stderr)
    for kind, root, referenced in (("blobs", out / "content", blobs), ("packs", out / "packs", packs)):
        pruned = 0
        for path in root.rglob("*") if root.is_dir() else []:
            if path.is_file() and path.name not in referenced:
                path.unlink()
                pruned += 1
        if pruned:
            print(f"[assemble] pruned {pruned} unreferenced {kind}")

    if targets:
        write_json(out / "latest" / "release.json", release)
    else:
        print("[assemble] warning: no v3 targets — latest/release.json omitted", file=sys.stderr)


# Release target -> tauri-plugin-updater platform key.
TAURI_PLATFORMS = {"windows-x64": "windows-x86_64", "macos-arm64": "darwin-aarch64", "linux-x64": "linux-x86_64"}


def launcher_manifests(out: Path, launcher: dict, cdn_url: str) -> dict | None:
    """Write launcher/latest.json for the published launcher; returns its desktop.json, or None if incomplete."""
    files = [p["url"] for p in launcher.get("platforms", {}).values()]
    files += [u["url"] for u in launcher.get("updater", {}).values()]
    if not files or not all((out / f).is_file() for f in files):
        print(f"[assemble] warning: launcher {launcher.get('version')} files missing — not published",
              file=sys.stderr)
        return None
    write_json(out / "launcher" / "latest.json", {
        "version": launcher["version"],
        "notes": launcher.get("notes", ""),
        "pub_date": launcher.get("publishedAt", ""),
        "platforms": {
            TAURI_PLATFORMS[name]: {"signature": u["signature"], "url": f"{cdn_url}/{u['url']}"}
            for name, u in launcher["updater"].items() if name in TAURI_PLATFORMS
        },
    })
    return {
        "schema": 2,
        "kind": "launcher",
        "revision": launcher["version"],
        "version": launcher["version"],
        "productSha": launcher.get("productSha", ""),
        "publishedAt": launcher.get("publishedAt", ""),
        "platforms": launcher["platforms"],
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", required=True)
    ap.add_argument("--previous")
    ap.add_argument("--wasm")
    ap.add_argument("--desktop")
    ap.add_argument("--assets")
    ap.add_argument("--launcher")
    ap.add_argument("--cdn-url", default="https://static.idleot.com",
                    help="public bundle root (absolute URLs in launcher/latest.json)")
    ap.add_argument("--keep-wasm", type=int, default=3)
    ap.add_argument("--keep-releases", type=int, default=3)
    ap.add_argument("--keep-launcher", type=int, default=2)
    args = ap.parse_args()
    cdn_url = args.cdn_url.rstrip("/")

    out = Path(args.out)
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)

    previous = slice_dir(args.previous)
    wasm = slice_dir(args.wasm)
    desktop = slice_dir(args.desktop)
    assets = slice_dir(args.assets)
    launcher_slice = slice_dir(args.launcher)

    prev_sources = (load_json(previous / "latest" / "sources.json") if previous else None) or {}
    sources: dict = {
        "wasm": prev_sources.get("wasm"),
        "assets": prev_sources.get("assets"),
        "launcher": prev_sources.get("launcher"),
        "history": prev_sources.get("history") or {"wasm": []},
    }

    if previous:
        # Host-authoritative CDN: previous is manifests only (latest/ + releases/).
        # Blobs and client/launcher trees stay on the host; sync-cdn merges them.
        copy_tree(previous / "releases", out / "releases")
        prev_hints = previous / "hints.json"
        if prev_hints.is_file():
            shutil.copy2(prev_hints, out / "hints.json")

    prev_release = (load_json(previous / "latest" / "release.json") if previous else None) or {}
    release: dict = {
        "schema": 3,
        "revision": prev_release.get("revision", ""),
        "targets": dict(prev_release.get("targets") or {}),
    }
    if prev_release.get("launcher"):
        release["launcher"] = prev_release["launcher"]
    new_revisions = [r for s in (wasm, desktop) if s for r in import_v3(s, out, release["targets"])]
    if new_revisions:
        # Desktop revisions are dated (YYYYMMDD-sha); WASM ones are content hashes.
        lead = release["targets"].get("desktop") or release["targets"].get("web") or {}
        release["revision"] = list_paths(lead).split("/")[1] if list_paths(lead) else new_revisions[0]

    if wasm:
        copy_tree(wasm / "client", out / "client")
        sources["wasm"] = (
            load_json(slice_meta(wasm) / "wasm.json")
            or sources["wasm"]
        )
        # Ensure a web target even when the wasm slice has no content-web v3 list
        # (engine-only / client tree). emit_cip needs targets.web.wasm for /play;
        # things is attached later via THINGS_TARGETS once the assets list is known.
        wmeta = sources["wasm"] or {}
        wrev = wmeta.get("revision") or release.get("revision") or ""
        if wrev and (out / "client" / wrev / "wasm" / "tibia.js").is_file():
            web = release["targets"].setdefault("web", {})
            # Always pin engine to the wasm slice revision — setdefault kept a
            # stale previous engine and finish_v3 then rewrote wasm → missing tip.
            web["engine"] = wrev
            web["wasm"] = f"client/{wrev}/wasm"
            release["revision"] = wrev
    if desktop and (desktop / "installers").is_dir():
        # Qt CIP launcher archives from package_launcher.py (overwrites previous).
        shutil.rmtree(out / "installers", ignore_errors=True)
        copy_tree(desktop / "installers", out / "installers")
    write_json(out / "latest" / "update.json", RETIRED_UPDATE)
    things = next((t["things"] for t in prev_release.get("targets", {}).values() if t.get("things")), None)
    if assets:
        # The assets slice is authoritative for assets/ (store/outfits/items) and
        # usually for content-things. When assetsRevision matches the previous tip,
        # keep host launcher/assets-current in place (CI only pulls stamp JSON) and
        # skip re-lzma of multi-GB sprites.
        shutil.rmtree(out / "assets", ignore_errors=True)
        copy_tree(assets / "assets", out / "assets")
        # CIP store/payment art lives under /images/… (not only assets/store).
        if (assets / "images").is_dir():
            shutil.rmtree(out / "images" / "store", ignore_errors=True)
            shutil.rmtree(out / "images" / "payment", ignore_errors=True)
            copy_tree(assets / "images", out / "images")
        new_assets = load_json(slice_meta(assets) / "assets.json") or {}
        sources["assets"] = new_assets or sources["assets"]
        prev_sources = (load_json(previous / "latest" / "sources.json") if previous else None) or {}
        prev_assets_rev = ((prev_sources.get("assets") or {}).get("assetsRevision") or "")
        new_assets_rev = new_assets.get("assetsRevision") or ""
        prev_tip = (
            previous / "launcher" / "assets-current" / "assets.json" if previous else None
        )
        if (
            previous
            and new_assets_rev
            and new_assets_rev == prev_assets_rev
            and prev_tip is not None
            and prev_tip.is_file()
        ):
            print(f"[assemble] assets tip unchanged ({new_assets_rev}) — reuse host assets-current")
            # Stamps only (assets.json*) — sprites stay on the CDN host volume.
            dest = out / "launcher" / "assets-current"
            dest.mkdir(parents=True, exist_ok=True)
            for name in ("assets.json", "assets-macos.json", "assets.json.sha256"):
                src = previous / "launcher" / "assets-current" / name
                if src.is_file():
                    shutil.copy2(src, dest / name)
            if things and (previous / things).is_file():
                tdest = out / things
                tdest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(previous / things, tdest)
            (out / ".idleot").mkdir(parents=True, exist_ok=True)
            (out / ".idleot" / "reuse-assets").write_text(new_assets_rev + "\n")
        else:
            things = import_things(assets, out) or things
        # Loose /extras for /play Magical Archive (portal ensureSpellsExtrasFromCdn).
        # Prefer the assets slice; fall back to release-vendored extras/ for older
        # cdn-assets images that predate the extras publish.
        extras_src = assets / "extras"
        if extras_src.is_dir() and (extras_src / "spells-previews.json").is_file():
            copy_tree(extras_src, out / "extras")
            print("[assemble] extras/ ← assets slice (spells*.json for /play)")
        else:
            for name in ("spells.json", "spells-previews.json"):
                for cand in (
                    assets / "Contents" / "Resources" / "assets" / name,
                    Path(__file__).resolve().parent.parent / "extras" / name,
                ):
                    if cand.is_file():
                        dest = out / "extras" / name
                        dest.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(cand, dest)
                        break
            if (out / "extras" / "spells-previews.json").is_file():
                print("[assemble] extras/ ← Contents/assets or release/extras")
    elif not assets:
        # No assets slice this cut — still ship vendored extras for /play.
        vendored = Path(__file__).resolve().parent.parent / "extras"
        if (vendored / "spells-previews.json").is_file():
            copy_tree(vendored, out / "extras")
            print("[assemble] extras/ ← release/extras (no assets slice)")
    for name in THINGS_TARGETS:
        if name in release["targets"]:
            if things:
                release["targets"][name]["things"] = things
            else:
                release["targets"][name].pop("things", None)
    if launcher_slice:
        copy_tree(launcher_slice / "launcher", out / "launcher")
        sources["launcher"] = load_json(slice_meta(launcher_slice) / "launcher.json") or sources["launcher"]

    history = sources["history"]
    history["wasm"] = remember(history.get("wasm", []), (sources["wasm"] or {}).get("revision"), args.keep_wasm)
    releases = history.get("releases", [])
    for rev in sorted(new_revisions):
        releases = remember(releases, rev, args.keep_releases)
    history["releases"] = releases
    history["launcher"] = remember(
        history.get("launcher", []), (sources["launcher"] or {}).get("version"), args.keep_launcher
    )
    prune(out / "client", history["wasm"])
    prune(out / "launcher", history["launcher"])

    (out / "launcher" / "latest.json").unlink(missing_ok=True)
    launcher_desktop = launcher_manifests(out, sources["launcher"], cdn_url) if sources["launcher"] else None
    if launcher_desktop:
        release["launcher"] = {"version": launcher_desktop["version"]}
    else:
        release.pop("launcher", None)
    web = release["targets"].get("web")
    if web:
        # content-web is stamped with the WASM revision it was built with.
        web["wasm"] = f"client/{web['engine']}/wasm"
    finish_v3(out, release, history["releases"])

    web = release["targets"].get("web")
    if web:
        # The portal's OTC login "needUpdate" check compares browser clients against this.
        w = sources["wasm"] or {}
        write_json(out / "latest" / "client-version.json", {
            "revision": web["engine"],
            "productSha": w.get("productSha", "") if w.get("revision") == web["engine"] else "",
            "assetsRevision": (sources["assets"] or {}).get("assetsRevision", ""),
        })
    else:
        print("[assemble] warning: no web target — latest/client-version.json omitted", file=sys.stderr)

    if launcher_desktop:
        write_json(out / "latest" / "desktop.json", launcher_desktop)
    else:
        print("[assemble] warning: no launcher published — latest/desktop.json omitted", file=sys.stderr)

    if not any(t.get("things") for t in release["targets"].values()):
        print("[assemble] warning: no assets slice — targets carry no things list", file=sys.stderr)

    write_json(out / "latest" / "sources.json", sources)
    (out / "healthz").write_text("ok\n")

    from cip_package import emit_cip

    # Prefer the client revision for CIP launcher packages; fall back to legacy Tauri version.
    launcher_version = release.get("revision") or (sources.get("launcher") or {}).get("version") or "dev"
    extra: list[Path] = []
    launcher_root = out / "launcher"
    if launcher_root.is_dir():
        for path in launcher_root.iterdir():
            if path.is_file() and path.suffix.lower() in {".dmg", ".exe", ".run", ".appimage", ".zip"}:
                if path.name.startswith("IdleOT-"):
                    continue  # produced by emit_cip itself
                extra.append(path)
    emit_cip(out, cdn_url, str(launcher_version), extra)

    # Gate /play tips: empty package.json stubs must never ship.
    web = release["targets"].get("web") or {}
    lw = out / "launcher" / "launcher-web-current" / "launcher.wasm"
    tw = out / "launcher" / "tibiaclient-web-current" / "tibia.wasm"
    things_rel = web.get("things")
    things_path = out / things_rel if things_rel else None
    if not lw.is_file() or not tw.is_file():
        raise SystemExit(
            f"[assemble] refusing empty web tip "
            f"(launcher.wasm={lw.is_file()} tibia.wasm={tw.is_file()} "
            f"web={web!r}) — check wasm engine pin"
        )
    if not things_rel or not things_path or not things_path.is_file():
        raise SystemExit(
            f"[assemble] refusing release without web.things list "
            f"(things={things_rel!r}) — /play Update needs content-things.json"
        )
    previews = out / "extras" / "spells-previews.json"
    if not previews.is_file():
        raise SystemExit(
            "[assemble] refusing release without extras/spells-previews.json — "
            "republish cdn-assets (make -C apps/qtclient publish-assets ARGS='things --push')"
        )

    total = sum(f.stat().st_size for f in out.rglob("*") if f.is_file())
    print(f"[assemble] bundle {total / 1e6:.1f} MB → {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
