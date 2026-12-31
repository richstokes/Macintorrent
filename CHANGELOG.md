# Changelog

Newest first.

## Unreleased

Nothing yet.

## 0.1.5 - 2026-12-31

- If a download can't be saved, because the disk is full or the folder is read-only, the torrent shows an error and you're told why. Resume tries again
- Slow peers that were being ignored are let back in once a torrent has finished downloading

## 0.1.4 - 2026-12-31

- Quick changes to which files to download, or their priority, no longer undo each other
- Commands such as Remove and Pause only apply to selected torrents you can see, not ones hidden by a filter or search
- Torrents added from the watched folder no longer change what's selected
- You're told about files in the watched folder that aren't valid torrents
- Resume All includes torrents that stopped with an error
- Resuming a stopped torrent while its data is being verified is no longer undone when that ends
- The seeding limit applies again after a torrent has downloaded more files
- Double-clicking Add no longer shows an error
- The seeding ratio in Settings can't be set to zero, which turned the limit off without saying so
- Blocklists in DAT format can mark addresses as allowed
- If exporting a torrent file fails, the message gives the real reason
- If data can't be moved because of a file with the same name, the message says so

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
