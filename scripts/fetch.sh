#!/usr/bin/env bash
# Download what the build workload needs into bench/.cache, so runs work offline.
set -euo pipefail

# --- options, override from the environment ---
RUST_REPO="${RUST_REPO:-https://github.com/BurntSushi/ripgrep}"
RUST_TAG="${RUST_TAG:-16.0.0}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="$ROOT/bench/.cache"
mkdir -p "$CACHE"

if [[ ! -d "$CACHE/rust" ]]; then
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$RUST_TAG" "$RUST_REPO" "$CACHE/rust"
  rm -rf "$CACHE/rust/.git"
fi
CARGO_HOME="$CACHE/cargo" cargo fetch --quiet --locked --manifest-path "$CACHE/rust/Cargo.toml"

# Install here once: pnpm asks the registry for metadata even with --offline
if ! cmp -s "$ROOT/bench/fixtures/web/pnpm-lock.yaml" "$CACHE/web/pnpm-lock.yaml"; then
  rm -rf "$CACHE/web"
  cp -r "$ROOT/bench/fixtures/web" "$CACHE/web"
  pnpm --dir "$CACHE/web" install --frozen-lockfile --package-import-method copy --silent
fi
echo "fetch: downloads are in $CACHE"
