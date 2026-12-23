# CI build cache composites

Vendored from qtclient (`qtclient/qtclient/.github/actions/cache-*`).
Keep in sync when qtclient changes the contract (paths, keys, GHCR tip tags).
The `actions/cache` version may differ: it does not change the contract.

Use as `uses: ./.github/actions/cache-restore` (must live in **this** repo —
remote qtclient refs and `./_qtclient/...` break Release workflow startup).

Pack jobs must checkout **this** repo before idleot-client (into a subdir).
Checking idleot-client into `$GITHUB_WORKSPACE` wipes `.github/actions`.

Client jobs use them for ccache only (`kind: ccache`), with a `unique` per run:
entries are immutable, so a key two jobs share keeps only what the first one saved.
vcpkg goes through `scripts/vcpkg-cache.sh`.
