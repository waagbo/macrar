# MacRAR

A native Mac app for opening, creating and changing archives, including RAR and 7z.

MacRAR is an original app, not a port of WinRAR's code, and isn't affiliated with RARLAB or
win.rar GmbH. WinRAR is closed source, and its licence doesn't allow modifying or
reverse-engineering it. For RAR files, MacRAR runs RARLAB's own `rar` and `unrar`
command-line tools. They aren't bundled: see "RAR tools" below.

## The window

It uses the classic archiver arrangement, with MacRAR's own icons and look:

- a row of buttons: Pack, Extract, Test, Preview, Delete, Search, Convert, Details, Repair
- an address bar that also accepts paths inside archives, such as `~/Trip.zip/Photos`
- a file list that opens archives in place, with a `..` row to go back up
- panes for places and archive details, an Activity drawer for jobs, and a status bar

RAR comments, recovery data and locking are in the Commands menu.

## The Finder menu

Right-click an archive in Finder for:

- **Extract to…**, which asks where and how
- **Extract Here**, straight into the same folder
- **Extract to "Name/"**, into a folder named after the archive
- **MacRAR**, a submenu with Open, Test and Add to Archive

Other files and folders get **Add to Archive…**. Parts of a split archive count as one.
MacRAR shows a window only if a job takes a while, needs a password or goes wrong, and
quits afterwards if it wasn't already open.

macOS leaves new Finder extensions off. Open MacRAR once, then choose Turn On… under Finder in
its settings. From a terminal, `pluginkit -e use -i local.macrar.FinderMenu` does the same.

## Build

    ./scripts/build-app.sh      # makes build/MacRAR.app
    swift test

To compare with the official programs too, set `SEVENZIP` to 7-Zip's `7zz` and `STREAMTOOLS` to a
folder with `zstd` and `lz4`.

You need Xcode and macOS 14 or later. The app is signed for this Mac only. Giving it to other
people needs a Developer ID signature and notarization.

## Formats

| Format | Open | Create | Change | Password |
|---|---|---|---|---|
| RAR | yes, every kind with `unrar` or `rar` | yes, with `rar` | yes, with `rar` | yes |
| ZIP | yes | yes | yes | yes, AES-256 |
| 7z | yes | yes | yes | yes, AES-256 |
| TAR, plain or with gzip, bzip2 or xz | yes | yes | yes | no |
| TAR with zstd, LZ4, LZMA, lzip or compress | yes | no | no | no |
| ISO, CAB, XAR, CPIO, LHA, AR/DEB, RPM | yes | no | no | no |
| Single .gz, .bz2, .xz, .zst, .lz4, .lzma, .Z | yes | no | no | no |

Everything but RAR is built in: 7z and Zstandard come from the 7-Zip source, LZ4 is MacRAR's own
code, and the rest uses the libarchive in macOS. The only programs MacRAR unpacks with are `rar` and `unrar`.

RAR and 7z can also hide the file names behind the password and split an archive into parts.
Split archives, and locked or self-extracting RARs, can be opened but not changed. Any part of a
split archive opens the whole set.

Self-extracting `.exe` files open too, if what they carry is a RAR, 7z or ZIP. MacRAR reads the
archive behind the program and never runs or changes the program. In Finder, use Open With: MacRAR
is listed as an alternative and doesn't take over `.exe` files.

## How it treats your files

- Extracting doesn't overwrite unless you choose "Replace the existing file". Normally the new item gets a number.
- Changes are made on a copy, which replaces the archive only if everything worked.
- Entries that point outside the destination folder are skipped and counted in the job's result.
- Files from a downloaded archive keep the "downloaded" mark, so Gatekeeper still checks them.
- Passwords go to the RAR tools through standard input, not the command line.

## RAR tools

RARLAB's licence doesn't let other programs include `rar`. If you don't have it, MacRAR offers
to fetch it on first run, from its settings, and wherever something fails without it. It downloads RARLAB's own package from
rarlab.com over HTTPS, shows you the licence, and installs only if you agree, in
`~/Library/Application Support/MacRAR/RAR`. Copies from Homebrew or in `/usr/local/bin` work too.
Without it, MacRAR still opens ordinary RARs, but not ones with a password or in several parts.

`rar` is trial software: its licence asks you to buy it after 40 days.

RARLAB doesn't sign the tools as a registered developer or publish a checksum, so MacRAR can't
check them beyond the secure connection. It keeps the "downloaded" mark on them, and macOS blocks
them until you allow `rar` in System Settings › Privacy & Security.

## 7z

7z support is 7-Zip 26.06's own source code by Igor Pavlov, built into MacRAR. It is under the
GNU LGPL, with some parts under BSD licences or in the public domain. The files, their origin and their licence are in
`Sources/SevenZip`, and the app carries the licence too. The parts of 7-Zip that open RAR files
have an extra restriction and aren't included.

## Test archives

`TestArchives` has split, damaged and password-protected RAR and 7z files to try things on. Its
README lists them.

## Layout

- `Design`: the logo, made with an AI image generator. `scripts/make-icon.swift` turns it into the app icon.
- `Sources/CArchive`: declarations for the libarchive that ships with macOS
- `Sources/SevenZip`: 7-Zip's 7z engine, unchanged, and a small bridge to it
- `Sources/ArchiveKit`: listing, extracting, creating, changing, converting and searching archives
- `Sources/Common`: what the app and the Finder menu share
- `Sources/FinderMenu`: the Finder extension
- `Sources/MacRAR`: the app

## Versions

MacRAR follows [Semantic Versioning](https://semver.org). For an app, that means:

- **major**: something you rely on is removed or works differently, such as a format, a Finder menu item or a `macrar:` link
- **minor**: something new, with the old still working
- **patch**: only fixes

Until 1.0.0, a minor version may change things too. The version is written only in `VERSION`, and
the build puts it in the app. For a new one, change that file and `CHANGELOG.md`, commit, and tag
the commit `v` plus the version.

## Licence

Copyright © 2026 Vidar Waagbø.

MacRAR is free software: you can redistribute it and/or modify it under the terms of the GNU
General Public License as published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version. It comes without any warranty. See `LICENSE`.

The files in `Sources/SevenZip/7zip` are by Igor Pavlov and others and keep their own licences,
which are in `Sources/SevenZip/7zip/DOC`. All of them allow use in a GPL program.

RAR and WinRAR are names used by RARLAB and win.rar GmbH. MacRAR isn't made or endorsed by them,
contains none of their code, and its licence doesn't cover their `rar` and `unrar` tools.
