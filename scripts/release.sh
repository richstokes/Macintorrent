#!/bin/bash
# Builds Macintorrent.app (Apple Silicon), signs it with your Developer ID, notarizes it,
# wraps it in a DMG, publishes it as a GitHub release and points the Homebrew
# cask (richstokes/homebrew-tap) at it.
#
# Usage:
#   scripts/release.sh            # bump patch: v0.1.0 -> v0.1.1
#   scripts/release.sh minor      # v0.1.1 -> v0.2.0
#   scripts/release.sh major      # v0.2.0 -> v1.0.0
#   scripts/release.sh 1.4.2      # exact version
#   scripts/release.sh --dry-run  # build, sign and make the DMG, but don't notarize/tag/publish
#
# One-time setup:
#   1. A "Developer ID Application" certificate in your login keychain
#      (Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application)
#   2. Notary credentials stored under the profile name below:
#      xcrun notarytool store-credentials noodle-notary --key AuthKey_XXX.p8 --key-id XXX --issuer <issuer-id>
#      (an App Store Connect API key; --apple-id/--team-id with an app-specific password also works)
#
# What's under "Unreleased" in CHANGELOG.md is moved under the new version in a
# "Release x.y.z" commit, which is what gets tagged. It's pushed to main together
# with the tag, after notarization, so a failed release leaves nothing behind.
#
# It always releases origin/main, built in a temporary worktree, so local
# uncommitted or unpushed changes are never included. The DMG ends up in dist/.
#
# Env overrides: SIGN_ID (identity name or hash), NOTARY_PROFILE (default noodle-notary,
# the same credentials Noodle's releases use).
set -euo pipefail
cd "$(dirname "$0")/.."

NOTARY_PROFILE=${NOTARY_PROFILE:-noodle-notary}
REPO=richstokes/Macintorrent
DRY_RUN=0
BUMP=patch
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        patch|minor|major) BUMP=$arg ;;
        [0-9]*.[0-9]*.[0-9]*) BUMP=$arg ;;
        *) echo "Unknown argument: $arg" >&2; exit 1 ;;
    esac
done

die() { echo "error: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

# --- Preflight -------------------------------------------------------------

SIGN_ID=${SIGN_ID:-$(security find-identity -v -p codesigning \
    | sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Developer ID Application: .*/\1/p' | head -1)}
[[ -n "$SIGN_ID" ]] || die "no 'Developer ID Application' certificate in the keychain (see setup notes at the top of this script)"
SIGN_NAME=$(security find-identity -v -p codesigning | grep "$SIGN_ID" | sed -n 's/.*"\(.*\)"/\1/p' | head -1)

if (( ! DRY_RUN )); then
    [[ "$(uname -m)" == arm64 ]] || die "releases are built on Apple Silicon"
    command -v gh >/dev/null || die "gh CLI not installed"
    gh auth status >/dev/null 2>&1 || die "gh is not logged in"
    xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
        || die "no notarytool profile '$NOTARY_PROFILE' (see setup notes at the top of this script)"
fi

# Always release what's pushed to origin/main, built in a throwaway worktree so
# uncommitted or unpushed local work can't leak into a release.
if [[ -z "${MACINTORRENT_RELEASE_WORKTREE:-}" ]]; then
    git fetch -q origin main --tags
    WT=$(mktemp -d)/macintorrent-release
    git worktree add -q --detach "$WT" origin/main
    cleanup() { git worktree remove "$WT" || echo "note: left $WT behind, check it and remove it by hand" >&2; }
    trap cleanup EXIT
    echo "Building origin/main ($(git rev-parse --short origin/main)) in $WT"
    status=0
    MACINTORRENT_RELEASE_WORKTREE=1 SIGN_ID="$SIGN_ID" "$WT/scripts/release.sh" "$@" || status=$?
    mkdir -p dist
    [[ -f "$WT/dist/Macintorrent.dmg" ]] && cp "$WT/dist/Macintorrent.dmg" dist/Macintorrent.dmg
    # Pick up the release commit here too, when that's a plain fast-forward.
    if (( status == 0 && ! DRY_RUN )) && [[ "$(git branch --show-current)" == main ]]; then
        git merge -q --ff-only origin/main 2>/dev/null || echo "note: local main not updated; run git pull --rebase" >&2
    fi
    exit $status
fi

# --- Version ---------------------------------------------------------------

git fetch -q --tags 2>/dev/null || true
LAST=$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | head -1)
LAST=${LAST#v}
if [[ "$BUMP" == *.*.* ]]; then
    VERSION=$BUMP
elif [[ -z "$LAST" ]]; then
    VERSION=0.1.0
else
    IFS=. read -r MA MI PA <<<"$LAST"
    case "$BUMP" in
        major) VERSION="$((MA + 1)).0.0" ;;
        minor) VERSION="$MA.$((MI + 1)).0" ;;
        patch) VERSION="$MA.$MI.$((PA + 1))" ;;
    esac
fi
TAG="v$VERSION"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists"

# Only committed in this worktree for now; pushed once the build is notarized.
VERSION="$VERSION" TODAY=$(date +%F) perl -0pi -e \
    's/^## Unreleased\n\n(?!Nothing yet|## )/## Unreleased\n\nNothing yet.\n\n## $ENV{VERSION} - $ENV{TODAY}\n\n/m' CHANGELOG.md
if git diff --quiet -- CHANGELOG.md; then
    echo "warning: nothing under Unreleased in CHANGELOG.md" >&2
else
    git commit -q -m "Release $VERSION" -- CHANGELOG.md
fi
BUILD=$(git rev-list --count HEAD)

echo "Releasing Macintorrent $VERSION (build $BUILD), last release: ${LAST:-none}"
echo "Signing as: ${SIGN_NAME:-$SIGN_ID}"
(( DRY_RUN )) && echo "(dry run: no notarization, tag or release)"

# --- Build and sign the app ------------------------------------------------

step "Building app"
scripts/build-deps.sh
mkdir -p dist
if ! xcodebuild -project Macintorrent.xcodeproj -scheme Macintorrent -configuration Release \
        -destination "generic/platform=macOS" -derivedDataPath dist/DerivedData ARCHS=arm64 \
        MACINTORRENT_DEPS="${MACINTORRENT_BUILD_ROOT:-$HOME/Library/Caches/Macintorrent-build}/deps" \
        MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" build >dist/xcodebuild.log 2>&1; then
    grep -E 'error:' dist/xcodebuild.log | sort -u | head -20 >&2
    die "build failed"
fi
ditto dist/DerivedData/Build/Products/Release/Macintorrent.app dist/Macintorrent.app

step "Signing app"
codesign --force --timestamp --options runtime \
    --sign "$SIGN_ID" dist/Macintorrent.app
codesign --verify --strict --deep dist/Macintorrent.app

# --- DMG -------------------------------------------------------------------

step "Making DMG"
DMG=dist/Macintorrent.dmg
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R dist/Macintorrent.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Macintorrent $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
codesign --force --timestamp --sign "$SIGN_ID" "$DMG"

if (( DRY_RUN )); then
    echo
    echo "Dry run done: $DMG"
    exit 0
fi

# --- Notarize --------------------------------------------------------------

step "Notarizing (usually a few minutes)"
if ! xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json \
        | tee dist/notary.json | grep -q '"status" *: *"Accepted"'; then
    ID=$(sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' dist/notary.json | head -1)
    [[ -n "$ID" ]] && xcrun notarytool log "$ID" --keychain-profile "$NOTARY_PROFILE"
    die "notarization failed (see log above)"
fi
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature -v "$DMG"

# --- Publish ---------------------------------------------------------------

step "Tagging $TAG and publishing release"
git tag -a "$TAG" -m "Macintorrent $VERSION"
# Both or neither, so a tag can't end up on a commit that isn't on main.
if ! git push -q --atomic origin HEAD:refs/heads/main "refs/tags/$TAG"; then
    git tag -d "$TAG" >/dev/null
    die "couldn't push to main (did it move during the build?). Nothing was published; run this again"
fi

NOTES=$(cat <<EOF
Download **Macintorrent.dmg** below, open it and drag Macintorrent to Applications. Needs macOS 26 or later on Apple Silicon.

Or with Homebrew: \`brew install --cask richstokes/tap/macintorrent\`

EOF
)
# Asset is always called Macintorrent.dmg so the latest download link never changes:
# https://github.com/$REPO/releases/latest/download/Macintorrent.dmg
gh release create "$TAG" "$DMG" --repo "$REPO" --title "Macintorrent $VERSION" \
    --notes "$NOTES" --generate-notes

step "Updating the Homebrew cask"
# A failure here shouldn't undo a published release; say so and carry on.
"$(dirname "$0")/update-cask.sh" "$VERSION" "$DMG" || echo "warning: cask not updated; run scripts/update-cask.sh $VERSION" >&2

echo
echo "Released: https://github.com/$REPO/releases/tag/$TAG"
