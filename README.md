<img src="screenshots/icon.png" width="128" alt="Macintorrent icon">

# Macintorrent

A friendly BitTorrent client that feels at home on your Mac. Open a torrent file or magnet link, pick where it goes, and that's about it. There's plenty under the hood if you want to tinker.

<img src="screenshots/activity.png" alt="Macintorrent downloading three Linux ISOs, with a speed chart and piece map for the selected one">

## Install

You need a Mac with Apple Silicon (M1 or later) running macOS 26 or later.

With [Homebrew](https://brew.sh), paste this into Terminal:

```
brew install --cask richstokes/tap/macintorrent
```

Then open Macintorrent from Applications.

Recent Homebrew versions ask you to trust a third-party tap first; if it says so, run `brew trust richstokes/tap` and try again.

To update: `brew update && brew upgrade --cask macintorrent`

Or by hand: download [Macintorrent.dmg](https://github.com/richstokes/Macintorrent/releases/latest/download/Macintorrent.dmg), open it and drag Macintorrent into Applications.

## Getting started

- Drag a `.torrent` file onto the window, or paste a magnet link
- To open magnet links straight from your browser, click "Make Default" in Settings > General
- Click a torrent to see its files, peers, trackers and speed on the right. You can skip files you don't want
- Downloads carry on where they left off when you reopen the app

macOS may ask to let Macintorrent use your local network. That's for finding nearby peers and asking your router to forward a port, which helps with speed.

<img src="screenshots/info.png" alt="Macintorrent in light mode showing transfer details for an Ubuntu download">

## What it does

- Only talks to encrypted peers by default. You can relax that in Settings if a torrent struggles to find anyone
- Loads a peer blocklist and refreshes it each time you open the app
- Swaps out slow peers when a torrent has faster ones waiting
- Speed limits, with an alternate set you can put on a schedule
- Queueing, seeding limits, labels, a watch folder, and a menu bar item
- Can stick to one network interface, so transfers stop if your VPN drops
- Supports BitTorrent v1 and v2, magnet links, DHT, peer exchange, µTP, web seeds and WebTorrent
- Creates torrents too

Encryption and blocklists don't make you anonymous. Other peers can still see your IP address.

## Build it yourself

You'll need Xcode 26 or later and `cmake` (`brew install cmake`).

```
git clone https://github.com/richstokes/Macintorrent
cd Macintorrent
./build-and-run.sh
```

The first run also builds the libraries it depends on, so it takes a few minutes. [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) covers the code layout, tests and releases.

## Credits

The hard part is done by [libtorrent](https://www.libtorrent.org). Everything else it's built on is listed in [Acknowledgements.txt](Macintorrent/Resources/Acknowledgements.txt).

Free for noncommercial use under the [PolyForm Noncommercial License](LICENSE). Please only share things you have the right to share.
