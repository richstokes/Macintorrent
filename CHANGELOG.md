# Changelog

Newest first.

## Unreleased

Nothing yet.

## 0.1.3 - 2026-12-31

- Moving a torrent's data to the Trash leaves files you chose to skip alone, in case something of yours has the same name
- Quitting right after removing torrents no longer brings some of them back
- If finished data can't be moved to its folder, you're told and it's tried again the next time the app opens
- A failed Move Data no longer loses track of where the finished download belongs
- Watched torrent files wait for the download folder if it isn't available
- Turning off peer exchange also covers magnet links that are still being looked up
- Switching blocklists while one is downloading no longer brings back the old list at the next launch
- Moving several torrents up or down the queue keeps their order
- The port forwarding status keeps up with changes and shows the router's port

## 0.1.2 - 2026-12-31

- Fixed downloads and magnet links finding no peers while a VPN is connected
- A VPN that connects while the app is open is picked up

## 0.1.1 - 2026-12-31

- The add sheet remembers the last folder you saved to
- Moving a torrent's data to the Trash leaves unrelated empty folders alone, and clears out the torrent's own empty subfolders
- Fixed an error at the end of a download when the folder for unfinished downloads was the same as the destination
- Very large speed limits on a single torrent no longer turn into no limit
- Cancelling Create Torrent at the last moment no longer saves the file and starts seeding
- The Pause All and Resume All shortcuts work when they have to open the app first
- Slow peers keep being replaced on long downloads, and a peer is no longer counted twice
- Switching to RC4-only encryption reconnects the peers you already have
- Turning on the proxy password brings back the saved one, and Restore Defaults forgets it
- The sidebar returns to All when the last torrent with a label is removed

## 0.1.0 - 2026-12-31

- First release
