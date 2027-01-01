#!/bin/bash
# CI build for GitHub Actions (public repo standard runner).
# Env: MODE=probe|build, CHROMIUM_VERSION=<tag>
set -euo pipefail
export GIT_TERMINAL_PROMPT=0
# Tee everything into an artifact log so failures are readable without
# signing in to GitHub (the workflow uploads artifacts/ even on failure).
if [ -n "${GITHUB_WORKSPACE:-}" ]; then
  mkdir -p "$GITHUB_WORKSPACE/artifacts"
  exec > >(tee "$GITHUB_WORKSPACE/artifacts/ci.log") 2>&1
fi
export PS4='+ $(date -u +%H:%M:%S) '
set -x

MODE="${MODE:-probe}"
VERSION="${CHROMIUM_VERSION:?CHROMIUM_VERSION is required}"
ROOT="$HOME/chromium"
SRC="$ROOT/src"
export SCCACHE_DIR="${SCCACHE_DIR:-$HOME/.cache/sccache}"
export SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-9G}"

report() {
  echo "=== disk report: $1 ==="
  df -h / "$HOME" || true
  du -sh "$ROOT" "$SRC/out" "$SCCACHE_DIR" 2>/dev/null || true
  date -u +"time: %Y-%m-%dT%H:%M:%SZ"
}
trap 'report "exit"' EXIT

echo "mode=$MODE version=$VERSION"
nproc; free -h; report "start"

# Free disk space on the runner: remove large preinstalled toolchains
# that this build does not use (Chromium brings its own SDK/NDK/clang).
sudo rm -rf /usr/share/dotnet /opt/ghc /usr/local/lib/android \
  /usr/local/share/boost /opt/hostedtoolcache/CodeQL || true
report "after freeing disk"

# sccache for compile caching across jobs (persisted via Actions cache).
if ! command -v sccache >/dev/null; then
  sudo apt-get update -qq
  sudo apt-get install -y -qq sccache || echo "sccache install failed"
fi
sccache --version || echo "sccache unavailable (ok for probe)"

git config --global user.email "ci@example.invalid"
git config --global user.name "ci"

# depot_tools (shallow).
if [ ! -d "$HOME/depot_tools" ]; then
  git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git \
    "$HOME/depot_tools"
fi
export PATH="$HOME/depot_tools:$PATH"
# Bootstrap depot_tools (downloads its python etc.). This must run before
# DEPOT_TOOLS_UPDATE=0 is set, otherwise fetch/gclient refuse to start
# with "python3_bin_reldir.txt not found".
update_depot_tools
export DEPOT_TOOLS_UPDATE=0

# Fetch Chromium without history, then pin to the requested tag.
mkdir -p "$ROOT"
cd "$ROOT"
if [ ! -d "$SRC" ]; then
  fetch --nohooks --no-history android
fi
cd "$SRC"
git fetch --depth 1 origin "refs/tags/$VERSION"
git checkout -f FETCH_HEAD
gclient sync --no-history --nohooks --delete_unversioned_trees
report "after source fetch"

# System build dependencies, then Chromium hooks (clang, SDK, NDK, gn...).
sudo build/install-build-deps.sh --android --no-prompt
gclient runhooks
report "after runhooks"

# Configure the build.
mkdir -p out/Release
cp "$GITHUB_WORKSPACE/args.gn" out/Release/args.gn
gn gen out/Release
report "after gn gen"

if [ "$MODE" = "probe" ]; then
  echo "probe complete: source fetch + gn gen succeeded"
  exit 0
fi

# Build, bounded so the sccache cache can be saved before the 6h job limit.
# If ninja times out, the job still succeeds with an INCOMPLETE marker and
# the next run resumes from the compile cache.
sccache --start-server || true
set +e
timeout 280m autoninja -C out/Release chrome_public_apk
status=$?
set -e
sccache --show-stats || true
report "after build attempt"

mkdir -p "$GITHUB_WORKSPACE/artifacts"
if [ "$status" -eq 124 ]; then
  echo "build incomplete (ninja timeout); rerun to resume from sccache" \
    | tee "$GITHUB_WORKSPACE/artifacts/INCOMPLETE.txt"
  exit 0
fi
if [ "$status" -ne 0 ]; then
  echo "build failed with status $status" >&2
  exit "$status"
fi
find out/Release/apks -name '*.apk' -exec ls -lh {} \; \
  -exec cp {} "$GITHUB_WORKSPACE/artifacts/" \;
echo "build complete"
