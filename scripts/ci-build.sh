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
START_EPOCH=$(date +%s)

MODE="${MODE:-probe}"
VERSION="${CHROMIUM_VERSION:?CHROMIUM_VERSION is required}"
ROOT="$HOME/chromium"
SRC="$ROOT/src"
export SCCACHE_DIR="${SCCACHE_DIR:-$HOME/.cache/sccache}"
export SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-9G}"

# Retry a network-bound step with backoff. Run #5 died in gclient sync
# when an external mirror (freedesktop wayland-protocols) returned
# HTTP 429 during `git remote update`; that is transient and the sync
# resumes from already-fetched deps, so retrying beats failing the job.
retry() {
  local attempt=1 delay=60
  until "$@"; do
    if [ "$attempt" -ge 3 ]; then
      echo "retry: giving up after $attempt attempts: $*" >&2
      return 1
    fi
    echo "retry: attempt $attempt failed, sleeping ${delay}s: $*"
    sleep "$delay"
    attempt=$((attempt + 1)); delay=$((delay * 3))
  done
}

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

# sccache for compile caching across jobs (persisted via Actions cache),
# plus the few system libraries host tools may link against. Use the
# pinned upstream release binary, not apt's 0.7.7: that old version
# classified every Chromium compile in run #6 as non-cacheable
# (-fmodules / -Xclang unknown flags, 0 cache writes), so nothing was
# ever saved to resume from. args.gn also disables clang modules.
# Try apt without apt-get update first (the runner's package lists are
# fresh enough and update alone took ~100s in run #4).
SCCACHE_VERSION="v0.23.0"
if ! command -v sccache >/dev/null; then
  tmp="$(mktemp -d)"
  base="https://github.com/mozilla/sccache/releases/download/$SCCACHE_VERSION"
  asset="sccache-$SCCACHE_VERSION-x86_64-unknown-linux-musl.tar.gz"
  if retry curl -fsSL -o "$tmp/$asset" "$base/$asset" \
     && retry curl -fsSL -o "$tmp/$asset.sha256" "$base/$asset.sha256" \
     && (cd "$tmp" && sha256sum -c "$asset.sha256") \
     && tar -xzf "$tmp/$asset" -C "$tmp" --strip-components=1; then
    sudo install -m 0755 "$tmp/sccache" /usr/local/bin/sccache
  else
    echo "sccache release download failed; falling back to apt"
    sudo apt-get install -y -qq sccache \
      || { sudo apt-get update -qq && sudo apt-get install -y -qq sccache; } \
      || echo "sccache install failed"
  fi
  rm -rf "$tmp"
fi
sudo apt-get install -y -qq file libnss3 \
  || { sudo apt-get update -qq && sudo apt-get install -y -qq file libnss3; } \
  || echo "file/libnss3 install failed"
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
  retry fetch --nohooks --no-history android
fi
cd "$SRC"
retry git fetch --depth 1 origin "refs/tags/$VERSION"
git checkout -f FETCH_HEAD
# -j4 caps parallel dep fetches (runner has 4 CPUs anyway), which also
# reduces burst load on small external mirrors that rate-limit (429).
retry gclient sync --no-history --nohooks --delete_unversioned_trees -j 4
report "after source fetch"

# Chromium hooks (clang, SDK, NDK, gn...). Deliberately NOT running
# build/install-build-deps.sh: in run #4 it took 48 minutes installing
# desktop/i386 libraries (gtk, i386 libs) that an Android arm64 build
# does not use, which pushed ninja past the job timeout and lost the
# whole sccache. Chromium bundles its toolchain; the minimal system
# packages above are installed with sccache.
retry gclient runhooks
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

# Build, bounded so the sccache cache can be saved before the job limit
# (timeout-minutes: 350 in the workflow). The budget is computed from
# elapsed time, not fixed: run #4 used a fixed 280m ninja timeout after
# ~87m of setup, the job was cancelled at 350m, actions/cache's post step
# was skipped, and all compile work was lost. Finish ninja by start+322m,
# leaving ~28m for stats, cache save and artifact upload.
# If ninja times out, the job still succeeds with an INCOMPLETE marker and
# the next run resumes from the compile cache.
ELAPSED_MIN=$(( ($(date +%s) - START_EPOCH) / 60 ))
NINJA_BUDGET_MIN=$(( 322 - ELAPSED_MIN ))
if [ "$NINJA_BUDGET_MIN" -lt 30 ]; then NINJA_BUDGET_MIN=30; fi
echo "elapsed=${ELAPSED_MIN}m ninja_budget=${NINJA_BUDGET_MIN}m"
sccache --start-server || true
set +e
timeout "${NINJA_BUDGET_MIN}m" autoninja -C out/Release chrome_public_apk
status=$?
set -e
sccache --show-stats || true
# Flush/stop the server so the cache directory is consistent for saving.
sccache --stop-server || true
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
