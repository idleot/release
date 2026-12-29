# idleot/release

Public release orchestrator for IdleOT, plus the CDN site tree sync. It is
public so client builds (macOS / Windows included) and waiting on other builds
cost no Actions minutes. Engine source stays in private repos.

## Cutting a release

**One step:** push submodule pins, then tag. Every tag is an **atomic full cut**
(`components=all`): qtclient host + IdleOT packs + server + portal build, then one
promote. Release does **not** depend on qtclient `main` already having published
the qtclient pin — it dispatches qtclient `Client:ci` at that SHA when host ORAS is
missing.

```bash
# After pushing qtclient / crystalserver / portal / idleot-client pins:
git tag -a v1.4.0 -m "notes"
git push origin v1.4.0
```

`idleot/idleot` `tag-release.yml` dispatches **Release** with `ref=v1.4.0`,
`components=all`, and `build_if_missing=true`.

```
resolve (all components)
  -> client-sdk (+ kit gate) ‖ server image ‖ portal image
  -> client-{plat} ‖ client-wasm: pack (MODULE / wasm .a) → product tip
  -> assemble tips (qtclient+pack tag)
  -> bundle -> verify -> record-live
  -> deploy server → CDN tip flip → portal | Pages
  -> :latest = live, GitHub Release on the umbrella tag
```

Client path:

1. **Ensure qtclient SDK + CIP Qt kits** — `scripts/ensure-qtclient-build.sh`
   dispatches public `qtclient` `Client:ci` when `client-sdk` ORAS is missing and
   waits for that tip only (not the desktop/wasm matrix). Then
   `scripts/ensure-qt-kits.sh` fail-fast-checks CIP Qt kits for
   linux/macos/windows/wasm (~15m max). Stock `client-{plat,wasm}` ORAS are not
   a release gate.
2. **Pack step** of `client-{plat}` (`build-pack.yml`) — IdleOT mod against the SDK alone (desktop
   MODULE `mods/idleot/native/mod.*`, wasm static-ABI `.a`). Retries pull
   `pack-mod-idleot-{plat}:{pack_tag}` from GHCR and skip compile.
3. **Tip step** of the same job — `QTCLIENT_MOD_PREFIXES=<pack install prefix>` → product tip
   (`desktop.sh` / `wasm.sh`). Desktop tips must ship `native/mod.*` (signed
   before the app); wasm tips must not (pack linked into `tibia.wasm`).
4. **Assemble** → GHCR slices tagged
   `${idleot_client_sha}-host-${qtclient_sha}` (and aliased to `:${qtclient_sha}`).

qtclient publishes `client-sdk` and `client-sdk-wasm`; Release builds the IdleOT
mod and product tip. Stock tips still come from qtclient's own CI (ccache seed).

There is **no portal login gate**. Releases match CIP: bounce/restart the game
world (clients see unreachable / connection-lost), flip
`https://static.idleot.com` tips, then portal. Package updates stay in the
launcher (`/launcher/tibiametadata.json`).

- **Promote** — `scripts/deployctl` with `IDLEOT_DEPLOY_BACKEND=compose-ssh`
  (default): SSH + `docker compose` at `/opt/idleot/stack`. Apps:
  `server` / `portal` / `cdn`.
- **CDN** — thin `ghcr.io/idleot/cdn:runtime-*` (nginx + config). Site tree on
  the host at `/data/idleot-cdn/html` (compose bind-mount). Bundle uploads
  immutable blobs with `sync-cdn.sh blobs` and stages the launcher packages in
  `next-launcher/`, then Deploy CDN runs `sync-cdn.sh flip`, which swaps
  `latest/`, `releases/` and `launcher/`. Public tip:
  `https://static.idleot.com`.
- **Auto rollback** — restores server/portal tags and `sync-cdn.sh rollback`
  for `latest/` and `launcher/` on the volume, if this run had flipped them.

- **Tag cuts** — always `components=all` (server + clients + portal together).
- **Manual** — `components` = `auto | all | client | server | portal |
  launcher | server+portal | assets` (`auto` = pin-diff since previous `v*`).
- **Rollback** — older tag + `skip_build`.
- **GitHub has no free macOS machine** — `scripts/mac-runner-once.sh v1.4.0` starts the
  release with your Mac doing its macOS jobs. One run only; nothing to undo afterwards.
  `--qt COMMIT` does the same for the Qt kits build of qtclient/Qt5.

### Speed

Wall-clock ≈ `max(slowest client job, server, portal) + bundle + promote`. Publish CIP Qt kits before tagging (kit gate fails in
~15m). Tips already in GHCR → ~20m (bundle floor). The slowest
client job is usually Windows.

The tip step builds the whole qtclient host (the pack's brand and QML overrides are
baked in), so its speed is the ccache hit rate (`ccache -s` at the end of the step).
Caches:

- **ccache** — one Actions entry per platform, `ccache-pack-<os>-…`. Each build
  restores the newest, saves its own, and deletes the ones it replaces.
- **vcpkg** — read from qtclient's GHCR tip. Only archives GHCR lacks go to the
  Actions cache (`vcpkg-local-…`); a lent Mac needs this because its
  compiler differs from the hosted runner's.
- **Qt kits** (`.cache/qt-kit/`) in the Actions cache, built packs on GHCR.

Only a Release builds the client; there is no separate warm build. Tips already in
GHCR for the same qtclient + pack pin are reused.

`client-builder-linux` is built
in-repo for a future linux container path (image needs cmake/oras/zstd first).

## Privacy

This repo is public; the engines are not.

- Product client is **tibia** (qtclient, compiled QML). Desktop slice is
  `qtclient-desktop`; WASM slice is `qtclient-wasm` (legacy `tibia-wasm` + `otclient-wasm` aliases
  still pushed for one release cycle).
- Compiler output goes to files; logs show only an error summary.
- Opaque caches only: pinned Qt SDK/emsdk and **ccache** object stores (no
  source trees in cache artifacts).
- Site artifacts retain 2 days; slice images are private GHCR packages.
- No `pull_request` workflows; secrets live in the `release` environment.

## CDN bundle layout

All URLs inside manifests are relative to the bundle root.

```
latest/client-version.json   {revision, productSha, assetsRevision}
latest/desktop.json          launcher installers
latest/release.json          schema 3 targets
releases/<rev>/*.json        v3 file lists
content/<aa>/<sha256>        content-addressed blobs
packs/<aa>/<sha256>.zip      zip packs
client/<rev>/wasm/...        WASM (kept revisions)
launcher/...                 launcher installers
assets/...                   store / outfits / items
healthz
```

| Slice | Image | Built by |
|-------|-------|----------|
| WASM | `ghcr.io/idleot/qtclient-wasm:<pack>-host-<qtclient-sha>` (+ SHA alias; legacy `otclient-wasm`) | `build-client.yml` (ensure qtclient host + pack, assemble tip) |
| Desktop store | `ghcr.io/idleot/qtclient-desktop:<pack>-host-<qtclient-sha>` (+ qtclient SHA alias) | same |
| Thin CDN runtime | `ghcr.io/idleot/cdn:runtime-<hash>` | `bundle.yml` builds from `qtclient/portal` `apps/cdn/` (nginx config only) |
| Assets | `ghcr.io/idleot/cdn-assets` | `publish-assets --push` |

Targets — `IDLEOT_CDN_TARGETS`: `image` (default), `pages`, or `image,pages`.

## Setup

| Name | Where | Purpose |
|------|-------|---------|
| `RELEASE_TOKEN` | `release` env secret | PAT for private repos / dispatch |
| `CDN_SSH_HOST`, `CDN_SSH_KEY` | `release` env secret | rsync site tree + compose promote |
| `CDN_SSH_USER` | `release` env secret (optional) | default `root` |
| `IDLEOT_CDN_URL` | repo / env variable | default `https://static.idleot.com` (never `cdn.idleot.com`) |
| `IDLEOT_TIP_VARIANT` | assemble env (optional) | CipSoft tip `packages[].variant`: `regular` (prod, default), `test` (qa), `beta` (remote-dev), `preview` (reserved). Sets `directoryname` to `IdleOT{,Test,Beta,Preview}.app` |
| `IDLEOT_CDN_TARGETS` | repo variable | `image` / `pages` / `image,pages` |
| `CDN_REMOTE_ROOT` | `release` env variable (optional) | default `/data/idleot-cdn` |
| `COMPOSE_REMOTE_DIR` | `release` env variable (optional) | default `/opt/idleot/stack` |
| macOS / Windows signing secrets | `release` env (optional) | as before |

Host one-time: umbrella `deploy/stack/bootstrap.sh` (or OpenTofu SSH
bootstrap) installs Traefik + compose + Portainer and bind-mounts
`/data/idleot-cdn/html`. See [`deploy/README.md`](../../deploy/README.md).

Desktop launchers baked with `https://cdn.idleot.com` (retired) must be
reinstalled from `/download` after a release that ships `static.idleot.com`
as `IDLEOT_CDN_URL`. Tip `tibiametadata.json` absolute URLs also use static.

## Binary pack / update contract (CIP)

Desktop and browser share one CIP package protocol:

| Layer | CDN path | Installer |
|-------|----------|-----------|
| Launcher binary | `launcher/launcher-*-current/` | Bootstrap / first run |
| Client engine | `launcher/tibiaclient-*-current/` + `content/` | Launcher `installPackage` |
| Things / assets | `launcher/assets-current/` + `content/` (+ `/packs` zips on web) | Launcher `installAssets` / things packs **before Play** |
| Live tip | `latest/release.json`, `tibiametadata.json` | Tip flip only |
| CIP tips | `/launcher/…`, `/hints.json`, `/images/…` | Same origin as IdleOT `/latest` |

`emit_cip` (during Bundle assemble) writes `tibiametadata.json` for
`windows` / `macos` / `linux` / `web`. Payloads are lzma-alone, content-addressed
under `content/<aa>/<sha>`. Version stamps: `package.json.version` and
`assets.json.sha256`. Tip channel: set `IDLEOT_TIP_VARIANT` when assembling
(`regular` / `test` / `beta`); launcher clients set `IDLEOT_VARIANT` (+ optional
`IDLEOT_CDN_URL` for remote-dev) to install into the matching
`packages/<directoryname>/`. Local play uses `make qtclient desktop run` (tip
client binary). Launcher tip testing is `make qtclient launcher run`.

Release path for binaries:

```text
tag → resolve → build missing images → assemble+emit_cip
  → sync-cdn blobs → server bounce (if needed) → sync-cdn flip latest/releases/launcher
```

- **Desktop:** `qtclient-desktop` + installers → `tibiaclient-{windows,macos,linux}-current`
- **Browser:** `qtclient-wasm` → `tibiaclient-web-current` + `launcher-web-current`.
  Both carry the tip pack as desktop does: the client package has the engine
  and `mods/<id>/` in `Contents/MacOS` (CipSoft's bundle layout), the launcher
  package has `mods/<id>/` brand (`brand.json`, `mod.json`, `images/launcher/`)
- **Things:** shared `assets-current` + packs for all platforms
- Portal `/play` and the desktop launcher both read `/launcher/tibiametadata.json` only

## Desktop launcher

The Qt launcher ships with the client/CDN bundle. Installers are listed by
`/download` from `latest/desktop.json`: `IdleOT-windows-x64.exe` (per-user NSIS
setup), `IdleOT-macos-arm64.dmg` and `IdleOT-linux-x64.run` (self-extracting,
per user). qtclient's `package_launcher.py` builds them; the launcher finds the
CDN through the `mods/idleot/brand.json` staged next to it.

Every private package (`qtclient-wasm`, `qtclient-desktop`, `cdn`, `cdn-assets`,
`crystalserver`) grants this repo **Actions access: Admin**. Portal images stay
in `idleot/portal`; release only points the stack at `portal:<sha>`.
