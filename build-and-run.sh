#!/bin/bash
# Builds Macintorrent and launches it.
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  cat <<USAGE
Usage: ./build-and-run.sh [options]
  --debug        Debug build (the default is Release)
  --no-run       Build only
  --test         Run the test suite instead of launching
  --install      Copy the app to /Applications and launch it from there
  --clean        Discard the app's build products first (keeps the native dependencies)
  -h, --help     Show this help

Environment:
  CODESIGN_IDENTITY   Signing identity (default: ad hoc). A real identity makes macOS
                      remember folder and notification permissions between builds.
  MACINTORRENT_BUILD_ROOT    Build location (default: ~/Library/Caches/Macintorrent-build)
USAGE
}

CONFIG=Release RUN=1 TEST=0 INSTALL=0 CLEAN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --debug) CONFIG=Debug ;;
    --no-run) RUN=0 ;;
    --test) TEST=1 ;;
    --install) INSTALL=1 ;;
    --clean) CLEAN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

xcodebuild -version >/dev/null 2>&1 || { echo "error: Xcode 26 or later is required (and selected with xcode-select)" >&2; exit 1; }

# Build outside the source tree. Dropbox would sync the output, and the extended
# attributes it adds make codesign fail.
export MACINTORRENT_BUILD_ROOT="${MACINTORRENT_BUILD_ROOT:-$HOME/Library/Caches/Macintorrent-build}"
DERIVED="$MACINTORRENT_BUILD_ROOT/DerivedData"
BUNDLE_ID=com.richstokes.macintorrent

scripts/build-deps.sh
[[ $CLEAN == 1 ]] && rm -rf "$DERIVED"

ARGS=(-project Macintorrent.xcodeproj -scheme Macintorrent -derivedDataPath "$DERIVED"
      -destination "platform=macOS,arch=$(uname -m)"
      MACINTORRENT_DEPS="$MACINTORRENT_BUILD_ROOT/deps" CODE_SIGN_IDENTITY="${CODESIGN_IDENTITY:--}")

# Dev builds show the last release they were built on top of, e.g. 0.1.9-dev.
LAST=$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || echo v0.0.0)
ARGS+=(MARKETING_VERSION="${LAST#v}-dev" CURRENT_PROJECT_VERSION="$(git rev-list --count HEAD 2>/dev/null || echo 1)")

LOG="$MACINTORRENT_BUILD_ROOT/xcodebuild.log"
build() {
  if ! xcodebuild "${ARGS[@]}" "$@" >"$LOG" 2>&1; then
    grep -E '(^error:|: error:|✘|\*\* .* FAILED)' "$LOG" | sort -u | head -40 >&2 || true
    echo "Full log: $LOG" >&2
    exit 1
  fi
}

if [[ $TEST == 1 ]]; then
  echo "==> Testing"
  # Keeps the tests away from the real settings, torrents and saved password.
  TEST_RUNNER_MACINTORRENT_DATA_DIR=$(mktemp -d)
  export TEST_RUNNER_MACINTORRENT_DATA_DIR
  build -configuration Debug test
  grep -E '(✔ Test run|Test run with)' "$LOG" || true
  exit 0
fi

echo "==> Building Macintorrent ($CONFIG)"
build -configuration "$CONFIG" build
APP="$DERIVED/Build/Products/$CONFIG/Macintorrent.app"

running() { [[ "$(osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null)" == true ]]; }
if [[ $RUN == 1 || $INSTALL == 1 ]] && running; then
  # Ask it to quit so it can save its torrents. Never kill it.
  echo "==> Quitting the running copy"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" || true
  for _ in {1..60}; do running || break; sleep 0.25; done
  running && { echo "error: Macintorrent is still running, quit it and try again" >&2; exit 1; }
fi

if [[ $INSTALL == 1 ]]; then
  rm -rf /Applications/Macintorrent.app
  ditto "$APP" /Applications/Macintorrent.app
  APP=/Applications/Macintorrent.app
fi

echo "==> Built $APP"
if [[ $RUN == 1 ]]; then open "$APP"; fi
