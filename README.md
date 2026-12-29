# DiskClean

[한국어](README.ko.md) · [Manual](https://jedikim.github.io/diskclean/)

A native macOS app that draws your disk as a map, tells you which items you can download or build again, and moves what you choose to the Trash or to your own external storage. You can put back anything it moved until you delete it for good.

![DiskClean showing recommendations as a list and as a map](docs/images/recommend-en.png)

- **Map proportional to size** of the whole disk, down to single large files
- **Recommendations with reasons**: package caches, build results, test output, AI model caches, old downloads and more
- **External storage**: move things to a USB drive, SSD, NAS or shared folder. The original is deleted only after the copy has been read back and compared
- **History** of everything you deleted, with the files that were inside, searchable even after they are gone
- **Careful with your work**: uncommitted or unpushed Git work, keys, databases and documents have to be confirmed one by one
- English and Korean. No account, no tracking, no administrator rights

## Build and install

There is no ready-made app to download, because it would not run: macOS blocks downloaded apps that Apple has not notarized. An app you build on your own Mac is not blocked. It takes one script. Use the latest macOS; it is built and tested on macOS 27.

```sh
xcode-select --install          # Apple's command line tools. Skip this if you have them or the latest Xcode
git clone https://github.com/jedikim/diskclean.git
cd diskclean
scripts/install.sh              # builds the app, puts it in Applications and opens it
```

The script also creates a signing certificate that stays in your login keychain. Without it, macOS would forget the app's permissions after every build. To update, quit the app and run `git pull && scripts/install.sh`.

## Permissions

DiskClean needs **Full Disk Access** to see Documents, Desktop, Downloads, the Trash and app folders. Only you can turn it on:

1. System Settings > Privacy & Security > Full Disk Access > turn on DiskClean. If it is not in the list, add it with +.
2. **Quit DiskClean and open it again.** macOS applies the change only when the app starts.

If it is turned on but DiskClean still says it is not, the entry belongs to an earlier build. Remove it with −, add it again with +, and reopen the app. Turning it off and on is not enough.

macOS may also ask for access to removable volumes, network volumes and the local network when you use external storage. Allow these. The [manual](https://jedikim.github.io/diskclean/#permissions) lists them all, and explains how to [set up external storage](https://jedikim.github.io/diskclean/#storage).

## Develop

| | |
|---|---|
| `scripts/test.sh [Suite…]` | Runs the tests. They only use temporary folders |
| `DISKCLEAN_LIVE_DISK=1 swift test --filter LiveStorageTests` | Also tries real volumes, as disk images in APFS, exFAT, FAT32 and Mac OS Extended |
| `DISKCLEAN_LIVE_STORAGE=/Volumes/backup swift test --filter LiveStorageTests` | Tries a real drive or share. Writes and deletes only its own files |
| `scripts/check-strings.sh` | Checks that every text is translated |
| `open build/DiskClean.app --args -demo recommend` | Opens the app with made-up data |
| `swift run -c release scanbench` | Scans without a window and prints the recommendations. Read-only |
| `scripts/build-app.sh` | Builds `build/DiskClean.app` without installing it |
| `scripts/screenshots.sh` | Takes the screenshots of the manual |

`Sources/CDirScan` reads directories (`getattrlistbulk`), `Sources/DiskCleanCore` holds the scanner, the rules, the moves and the records (SQLite), and `Sources/DiskClean` is the SwiftUI app. The rules are in [Classifier.swift](Sources/DiskCleanCore/Classifier.swift).

**Adding a language**: copy `Resources/ko.lproj`, translate the right-hand side, and add the language to `CFBundleLocalizations` and the `cp` line in `scripts/build-app.sh`.

**How a move to external storage works**: copy → flush to the device → read back and compare SHA-256 → record where the copy is → rename the original to a hidden name → check that no program is writing to it and no file changed → delete it. If the app dies at any point, the next launch finds the intact side from the record.

## License

[MIT](LICENSE). DiskClean deletes files, and it comes without warranty. Keep a backup.
