#!/bin/bash
# Points the Homebrew cask at a released version of Macintorrent.
#
# Usage: scripts/update-cask.sh 0.1.0 [path/to/Macintorrent.dmg]
#
# Writes Casks/macintorrent.rb in the tap repo (github.com/richstokes/homebrew-tap) and
# pushes it. Without a DMG path it downloads the release asset to get its checksum.
# release.sh calls this after publishing, so it normally never needs running by hand.
set -euo pipefail

VERSION=${1:?usage: update-cask.sh <version> [dmg]}
DMG=${2:-}
REPO=richstokes/Macintorrent
TAP=richstokes/homebrew-tap

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

if [[ -z "$DMG" ]]; then
    DMG="$WORK/Macintorrent.dmg"
    curl -fsSL -o "$DMG" "https://github.com/$REPO/releases/download/v$VERSION/Macintorrent.dmg"
fi
SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)

gh repo clone "$TAP" "$WORK/tap" -- -q
mkdir -p "$WORK/tap/Casks"
cat > "$WORK/tap/Casks/macintorrent.rb" <<CASK
cask "macintorrent" do
  version "$VERSION"
  sha256 "$SHA"

  url "https://github.com/$REPO/releases/download/v#{version}/Macintorrent.dmg"
  name "Macintorrent"
  desc "Native BitTorrent client"
  homepage "https://github.com/$REPO"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "Macintorrent.app"

  zap trash: [
    "~/Library/Application Support/com.richstokes.macintorrent",
    "~/Library/Caches/com.richstokes.macintorrent",
    "~/Library/HTTPStorages/com.richstokes.macintorrent",
    "~/Library/Preferences/com.richstokes.macintorrent.plist",
    "~/Library/Saved Application State/com.richstokes.macintorrent.savedState",
  ]
end
CASK

cd "$WORK/tap"
git add Casks/macintorrent.rb
if git diff --cached --quiet; then
    echo "Cask already at $VERSION"
else
    git commit -q -m "macintorrent $VERSION"
    git push -q origin HEAD
    echo "Cask updated to $VERSION ($SHA)"
fi
