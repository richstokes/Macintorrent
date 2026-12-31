# Development

```
./build-and-run.sh            # build and launch
./build-and-run.sh --test     # run the tests
./build-and-run.sh --help     # everything else
```

The first run downloads and builds the native dependencies (OpenSSL, Boost headers, libtorrent; pinned by checksum). They're linked statically, so the app doesn't depend on Homebrew. Build output goes to `~/Library/Caches/Macintorrent-build`, not the source tree, because syncing it with Dropbox or iCloud breaks codesigning.

## Layout

- `Macintorrent/Engine` - Objective-C++ wrapper around libtorrent. No C++ types leave this folder
- `Macintorrent/Model` - `TorrentEngine` (an actor that owns the session), `TorrentStore` (app state, polls once a second), preferences
- `Macintorrent/Views`, `Macintorrent/Settings`, `Macintorrent/App` - the UI
- `MacintorrentTests` - includes real transfers between two engines over loopback
- `project.yml` - source of `Macintorrent.xcodeproj`. Run `xcodegen` after changing it. Adding source files doesn't need that

## Things to know

- libtorrent gets a one-line patch in `scripts/build-deps.sh`. New peers are otherwise dialled in plaintext first even when encryption is preferred, which contradicts its docs
- App data lives in `~/Library/Application Support/com.richstokes.macintorrent`. Set `MACINTORRENT_DATA_DIR` to use a throwaway profile
- Dev builds are signed ad hoc, so macOS may ask for folder access again after a rebuild. Set `CODESIGN_IDENTITY` to a real identity to avoid that
- Slow peers get replaced only when a torrent is near its connection limit with at least 20 other peers to try. The rules and their constants are in `Macintorrent/Model/SlowPeerPolicy.swift`. To watch the decisions: `log stream --level debug --predicate 'subsystem == "com.richstokes.macintorrent" AND category == "engine"'`
- If a dependency is added or updated, update `Macintorrent/Resources/Acknowledgements.txt` too

## Releasing

Add a line under "Unreleased" in `CHANGELOG.md` for anything a user would notice, push to `main`, then:

```
scripts/release.sh            # patch bump; also takes minor, major or an exact version
scripts/release.sh --dry-run  # build and sign only
```

It builds, signs, notarizes and publishes `Macintorrent.dmg` as a GitHub release, then updates the cask in [richstokes/homebrew-tap](https://github.com/richstokes/homebrew-tap). Setup notes are at the top of the script. If only the cask step fails, run `scripts/update-cask.sh <version>`.
