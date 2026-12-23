<div align="center">

<img src="docs/icon.png" width="112" alt="">

# MacRAR

**The classic archive manager, made for the Mac.**

Open, create, change and repair RAR, ZIP, 7z and many more, in one window or right from Finder.

[What it does](#what-it-does) · [Formats](#formats) · [Get MacRAR](#get-macrar) · [Questions](#questions)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/window-dark.png">
  <img src="docs/window.png" width="920" alt="MacRAR showing the files in an archive, with places on the left and details about the archive on the right">
</picture>

</div>

macOS unpacks a ZIP and leaves it at that. MacRAR opens an archive like a folder: look around,
preview a file, take out just what you need, add something or delete it. It's a native Mac app,
follows light and dark mode, and is free and open source.

## What it does

### Extract your way

Take out everything or only a few files, and decide what happens with duplicate file names. By default
nothing is overwritten.

<p align="center"><img src="docs/extract.png" width="520" alt="Options for extracting: where to, what to do with duplicate file names, and whether to make a folder"></p>

### Right-click in Finder

- **Extract Here**, straight into the same folder
- **Extract to "Name/"**, into a folder named after the archive
- **Extract to…**, if you want to choose where and how
- **Add to Archive…**, for any files and folders

MacRAR stays out of the way: it shows a window only if a job takes a while, needs a password or goes wrong.

### Make archives

Pick a format, set a password, hide the file names too, or split a big archive into parts. ZIP and
7z use AES-256 encryption.

<p align="center"><img src="docs/new-archive.png" width="440" alt="Creating a 7z archive split into parts of 100 MB"></p>

### Search inside archives

Find a file even if you don't remember which archive it's in.

<p align="center"><img src="docs/search.png" width="560" alt="Search results for all PDF files, both in folders and inside RAR and 7z archives"></p>

### And the rest

- **Test** an archive for damage, and **repair** a RAR with its recovery data
- **Convert** archives from one format to another
- **Open split archives** from any part
- **Look into self-extracting `.exe` files** without running them
- **RAR extras:** comments, recovery data and locking

## Formats

| Format | Open | Create | Change | Password |
|---|:---:|:---:|:---:|:---:|
| ZIP | ✓ | ✓ | ✓ | ✓ |
| 7z | ✓ | ✓ | ✓ | ✓ |
| RAR | ✓ | ✓ * | ✓ * | ✓ |
| [TorrentZip and Torrent7z](#what-are-torrentzip-and-torrent7z) | ✓ | ✓ | ✓ | |
| TAR, also with gzip, bzip2 or xz | ✓ | ✓ | ✓ | |
| TAR with Zstandard, LZ4, LZMA, lzip or compress | ✓ | | | |
| Single `.gz` `.bz2` `.xz` `.zst` `.lz4` `.lzma` `.Z` files | ✓ | | | |
| ISO, CAB, XAR, CPIO, LHA, AR, DEB, RPM | ✓ | | | |
| Self-extracting `.exe` with a RAR, 7z or ZIP inside | ✓ | | | |

\* Needs RARLAB's own `rar`, which MacRAR can [install for you](#why-does-making-a-rar-need-something-extra).
Everything else is built in, including RARs with a password or in several parts.

Split archives, and locked or self-extracting ones, can be opened but not changed.

## Get MacRAR

**[Download the latest version](https://github.com/waagbo/macrar/releases/latest)**, open the `.dmg`
file and drag MacRAR to the Applications folder. You need a Mac with Apple silicon, and macOS 14 or
later. The download is signed, and Apple has checked it for malware.

Or install it with [Homebrew](https://brew.sh):

```bash
brew install --cask waagbo/tap/macrar
```

To get the Finder menu, open MacRAR's settings and choose **Turn On…** under Finder. macOS leaves
new Finder extensions off until you do.

You can also build it yourself, with Xcode:

```bash
git clone https://github.com/waagbo/macrar.git
cd macrar
./scripts/build-app.sh
open build/MacRAR.app
```

## Questions

### Why does making a RAR need something extra?

Opening RARs is built in, with the UnRAR source that RARLAB publishes for that. It may not be used to make a program
that creates RARs, so creating, changing and repairing them takes RARLAB's own `rar`, and its licence doesn't let
other apps include that.

MacRAR offers to fetch it the first time you open the app, and wherever it's needed. It downloads
RARLAB's own package from rarlab.com, shows you the licence, and installs it only if you agree. macOS
then asks you to allow `rar` in System Settings › Privacy & Security, because RARLAB doesn't sign it as a registered
developer. If you already have it from Homebrew, MacRAR uses that.

`rar` is trial software: its licence asks you to buy it after 40 days.

### What are TorrentZip and Torrent7z?

Ordinary ZIP and 7z archives of the same files are rarely identical: dates, order and settings differ. These two leave
nothing to chance, so everyone who packs the same files gets the same archive, byte for byte. Collections shared by
checksum rely on that. Any app that opens ZIP or 7z opens them too.

Dates and permissions aren't kept, and links can't be stored. If you add or delete something, MacRAR packs the
archive again so it stays a proper TorrentZip or Torrent7z. A large Torrent7z can take about 1 GB of memory to make.

### Is it safe with my files?

- Changes are made on a copy, which replaces the archive only if everything worked.
- Files in an archive that try to end up outside the folder you chose are skipped.
- Files from a downloaded archive keep the "downloaded" mark, so macOS still checks them.
- Passwords are never put on a command line, where other programs could see them.
- MacRAR goes online only to fetch `rar`, and only if you ask it to.

### Is this WinRAR for Mac?

No. MacRAR is an original app with the same familiar kind of layout. The only thing in it from
RARLAB is the UnRAR source, which they publish for other programs to open RARs with. MacRAR isn't made or endorsed
by RARLAB or win.rar GmbH, who use the names RAR and WinRAR.

## For developers

[docs/development.md](docs/development.md) covers building, tests, how the code is laid out and versions.
[CHANGELOG.md](CHANGELOG.md) lists what's new.

## Licence

Copyright © 2026 Vidar Waagbø.

MacRAR is free software: you can redistribute it and/or modify it under the terms of the GNU
General Public License as published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version. It comes without any warranty. See [LICENSE](LICENSE).

7z and Zstandard support is built from the [7-Zip](https://7-zip.org) source by Igor Pavlov, which keeps
[its own licences](Sources/SevenZip/7zip/DOC/License.txt).

Torrent7z archives are packed with the encoder from 7-Zip 4.65, also by Igor Pavlov, which is in the public domain.

RAR archives are opened with the [UnRAR](https://www.rarlab.com/rar_add.htm) source by Alexander Roshal, which keeps
[its own licence](Sources/UnRAR/unrar/license.txt). It's free to use, but not to make a program that creates RARs.
An [exception](UNRAR-EXCEPTION.txt) to the GNU General Public License lets MacRAR be combined with it.
None of these licences cover RARLAB's `rar`, which isn't part of MacRAR.
