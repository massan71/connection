# Connection

A native macOS file-transfer app: two panes side by side, a connection count that tunes itself, and an undo that works on servers.

![Two panes comparing a local folder with a server while files upload](docs/transfer.png)

Built with SwiftUI and AppKit, with no third-party dependencies.

## Connects to

- FTP and FTPS, SFTP, WebDAV
- Amazon S3, Cloudflare R2, Backblaze B2, Wasabi, DigitalOcean Spaces and other S3-compatible storage
- Azure Blob Storage
- Google Drive, Dropbox, OneDrive, SharePoint and Box
- SSH, with a built-in terminal
- Another Mac running Connection

## What's different

### Rewind

Uploads, renames and deletes are recorded on a timeline. Drag it back to see how a folder looked, then undo step by step or go straight back to that point. Old versions are kept on your Mac, not on the server, for 30 days and up to 5 GB. Changes larger than the limit you set ask first, because they can't be undone.

![Looking at a server folder as it was before four files were uploaded](docs/rewind.png)

### Edit in place

Double-click a file on a server to open it in an app on your Mac. Each time you save, it's sent back, and Rewind keeps the version before. If someone else changed the file in the meantime, Connection asks before replacing theirs. Text and code open in the editor chosen in Preferences.

### Watchtower

Watches a folder on a server. Connection takes a SHA-256 fingerprint of every file, checks again on a schedule, and tells you exactly what was added, changed or removed that wasn't done from this app. By default every file is read each time, which also finds changes that keep a file's size and date, but downloads the whole folder for every check. Checks only happen while Connection is running.

### Safe Publish

Uploads a whole folder out of sight, reads it back, then puts it in place of the live one with two renames, so visitors never see a half-uploaded site. The old version stays on the server under a hidden name, and undoing the change in Rewind brings it back. Works over SFTP, FTP and WebDAV.

### Live Folder

Keeps a folder on your Mac and one on a server the same, in both directions, while Connection is running. If a file was changed on both sides, you choose which to keep. If many files disappear at once, it asks before deleting them on the other side.

### Links that expire

Right-click a file on S3, Azure or Dropbox to copy a link that stops working by itself: after an hour, a day, 7 days or (Azure) 30 days. Dropbox links always last 4 hours. Until then, anyone with the link can download the file.

### Search and the menu bar

**Edit > Search Servers** finds files by name on all connected servers at once. An optional menu bar icon sends whatever you drop on it to a folder you choose, even with the window closed.

### Panels on each side

Six panels open under the files on either side, without covering them: Servers, Info, Transfers, Live, Rewind and Activity. Live lists the files being edited, Live Folders and watched folders. Each type of connection has its own color, so it's clear which side is which. Preferences covers light or dark appearance, what opens at launch and how transfers behave.

![The General page of Preferences](docs/preferences.png)

### FastAdapt

Connection measures throughput while it transfers and adds or removes parallel connections to find what works best for each server. It remembers the result for next time. Where the protocol allows it, large files are split across connections.

### Checked uploads

Every upload to S3, Azure, Google Drive, Dropbox, OneDrive, SharePoint, Box and WebDAV is compared with what the server received, using the checksum each service supports. A damaged copy is sent again, and reported if it keeps arriving damaged. WebDAV has no standard checksum, so there the file is read back, which takes extra time. SharePoint rewrites Office files as it stores them, so those can't be compared.

### Compare

Highlights what exists on only one side or differs in size, and sends the difference across in one click. It compares names and sizes in the two folders shown, not file contents.

### Bookmark bar

Your saved sites sit under the toolbar, one click away.

### Mount in Finder

Opens a folder on any connected server as a drive in Finder.

### Encryption at the source

Files and their names can be encrypted on your Mac with AES-256 before they are uploaded, so the storage provider sees neither.

### Anti-Tamper

An encrypted folder for artifacts that must not change, such as forensic evidence. From the app, items can't be replaced, renamed or deleted. Each one is logged with its SHA-256 fingerprint in a custody log that can be checked and exported.

![An Anti-Tamper folder holding case files](docs/anti-tamper.png)

### Mac to Mac

Pair two Macs and transfer directly between them, on a local network or over the internet. Keys are generated on each Mac, and private keys never leave it. The other Mac's identity is rechecked throughout the connection. A handover is signed by both Macs and leaves a proof that can be verified later.

### Tor and SOCKS

Any server can be reached through Tor or another SOCKS proxy. Connection asks before it uses a server that isn't encrypted.

![Saved connections](docs/connections.png)

## Install

With [Homebrew](https://brew.sh):

```bash
brew install --cask massan71/tap/connection
```

Connection is signed ad hoc and not notarized by Apple. The cask removes the quarantine flag after installing, so macOS opens it without a Gatekeeper warning.

### Or download it

Get `Connection-1.2.zip` from the [latest release](https://github.com/massan71/connection/releases/latest). It runs on Apple silicon and Intel Macs with macOS 14 or later.

Unzip it and move **Connection** to Applications. A downloaded copy is blocked by macOS the first time. Try to open it once, then go to **System Settings > Privacy & Security** and choose **Open Anyway**.

## Build it

You need macOS 14 or later and a recent Xcode. It is developed with Swift 6.4.

```bash
git clone https://github.com/massan71/connection.git
cd connection
scripts/package.sh
open build/Connection.app
```

Add `ARCHS="arm64 x86_64"` before `scripts/package.sh` for a build that runs on both kinds of Mac.

Google Drive, Dropbox, OneDrive, SharePoint and Box only let registered apps in. Register your own app with each service you use, then enter its client ID in **Preferences > Cloud**, which also shows the redirect address to use.

## Tests

```bash
scripts/test.sh
```

This runs the engine against small stand-in servers on localhost; it needs Python 3. Run some of the suites with, for example, `SUITES="ftp s3" scripts/test.sh`.

## Status

This is an early version. Please keep its limits in mind:

- FTP and SFTP uploads aren't compared with the server's copy, except in Anti-Tamper folders, which read every file back.
- The cloud services, S3 and Azure have been tested against stand-in servers, not the real ones.
- The Intel version has only been tested on an Apple silicon Mac, through Rosetta.
- Mac-to-Mac transfers have been tested between two copies on one Mac and over simulated networks, not between two physical Macs.
- The encryption and the custody and handover proofs have not been independently reviewed. Have an expert review them before relying on them for casework. A handover proof shows which Macs were involved, not which people.
- To connect two Macs over the internet, the app asks a public address service (Cloudflare's by default) for your public address. You can change it in Preferences.

## Layout

| Folder | Contents |
| --- | --- |
| `Sources/Connection` | The app |
| `Sources/FTPCore` | Protocols, FastAdapt, Rewind, encryption and Mac-to-Mac |
| `Sources/CCurl` | Small C layer over the system's libcurl and pseudo-terminals |
| `Sources/ftpcheck` | The engine's checks |
| `scripts` | Packaging, tests and stand-in servers |

Screenshots use made-up data and a server on the same Mac.

## License

[MIT](LICENSE)
