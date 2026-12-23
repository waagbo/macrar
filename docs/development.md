# Developing MacRAR

## Build and test

    ./scripts/build-app.sh      # makes build/MacRAR.app
    swift test

You need Xcode, macOS 14 or later, and a Mac with Apple silicon. Intel Macs aren't supported.
This way, the app is signed for this Mac only.

To compare with the official programs too, set `SEVENZIP` to 7-Zip's `7zz` and `STREAMTOOLS` to a
folder with `zstd` and `lz4`. For TorrentZip and Torrent7z, set `TORRENTZIP` and `TORRENT7Z` to copies of
[trrntzip](https://github.com/0-wiz-0/trrntzip) and [torrent7z](https://github.com/BubblesInTheTub/torrent7z), which come
with archives made by the original programs.

From a terminal, `pluginkit -e use -i com.waagbo.macrar.FinderMenu` turns on the Finder menu.

`TestArchives` has split, damaged and password-protected archives to try things on. Its README lists them.

## Layout

- `Design`: the logo, made with an AI image generator. `scripts/make-icon.swift` turns it into the app icon.
- `docs`: this page and the README's pictures, which show made-up files
- `Sources/CArchive`: declarations for the libarchive that ships with macOS
- `Sources/SevenZip`: 7-Zip's 7z engine and Zstandard decoder, unchanged, and a small bridge to them
- `Sources/Torrent7z`: the encoder from 7-Zip 4.65, unchanged, and what Torrent7z needs around it
- `Sources/UnRAR`: RARLAB's UnRAR source, unchanged, and a small bridge to it
- `Sources/ArchiveKit`: listing, extracting, creating, changing, converting and searching archives
- `Sources/Common`: what the app and the Finder menu share
- `Sources/FinderMenu`: the Finder extension
- `Sources/MacRAR`: the app

## What reads which format

- **RAR**: the UnRAR 7.30 source by Alexander Roshal, which has [a licence of its own](../Sources/UnRAR/unrar/license.txt).
  It may be used to open RAR archives, but not to make a program that creates them. `Sources/UnRAR/README.md` has the origin.
- **7z and Zstandard**: 7-Zip 26.06's own source by Igor Pavlov, under the GNU LGPL, with some parts under
  BSD licences or in the public domain. `Sources/SevenZip/README.md` has the origin and licences, and the app
  carries them too.
- **LZ4**: MacRAR's own code, `Sources/ArchiveKit/LZ4.swift`
- **Everything else**: the libarchive in macOS, limited to what it has built in, so it never starts other programs

## TorrentZip and Torrent7z

Both are written by MacRAR's own code, `TorrentZip.swift` and `Torrent7z.swift` in `Sources/ArchiveKit`, because the
originals are only under the GNU GPL. What makes the bytes come out the same:

- **TorrentZip** follows [trrntzip](https://github.com/0-wiz-0/trrntzip): names sorted with A–Z in lower case, fixed dates and header
  fields, zlib's highest level, and a comment with the checksum of the directory. trrntzip copies names as they are. MacRAR
  has to choose, and does what [RomVault describes](https://wiki.romvault.com/doku.php?id=torrentzip): the DOS code page
  if it has all the characters, otherwise UTF-8 and the flag for it. zlib is the one in macOS, which gave the same bytes as zlib 1.3.1 on
  every file tried. A test notices if that changes.
- **Torrent7z** follows the original for Windows, version 0.9.2beta: the encoder from 7-Zip 4.65 with two threads and fixed settings,
  that version's way of sorting and grouping files, a filter for `.exe`, `.dll`, `.ocx`, `.sfx` and `.sys`, and a
  signature at the end. The Linux version doesn't use the filter, so its archives with such files are different.

The tests compare with archives the originals made. There are few of those for Torrent7z, and none with more than one file with something in it.
The order of files, and capital letters outside A–Z, are therefore only checked against the original's source code.

## RARLAB's `rar`

Creating, changing and repairing RARs is left to RARLAB's own program. MacRAR looks for it in `~/Library/Application Support/MacRAR/RAR`, where its installer puts it,
and in the folders Homebrew, MacPorts and `/usr/local/bin` use. RARLAB doesn't sign it as a registered developer or
publish a checksum, so the installer can't check it beyond the secure connection to rarlab.com. It keeps
the "downloaded" mark on it, and macOS blocks it until the user allows it. Passwords go to it through standard input.

## Licence

MacRAR is under the GNU GPL, version 3 or later, with the extra permission in `UNRAR-EXCEPTION.txt`, without which it
couldn't be combined with UnRAR. Changes from others need to come under the same terms, extra permission included.
That also rules out adding code by others that is only under the GNU GPL.

## Versions

MacRAR follows [Semantic Versioning](https://semver.org). For an app, that means:

- **major**: something you rely on is removed or works differently, such as a format, a Finder menu item or a `macrar:` link
- **minor**: something new, with the old still working
- **patch**: only fixes

Until 1.0.0, a minor version may change things too. The version is written only in `VERSION`, and
the build puts it in the app.

## Releases

`scripts/release.sh` makes a disk image that opens on any Mac with Apple silicon: it signs the app, has Apple
check it (notarization), and attaches the approval to both the app and the image. It needs, once:

1. A **Developer ID Application** certificate, made in Xcode › Settings › Accounts › Manage Certificates.
2. A sign-in for Apple's notarization service, saved with `xcrun notarytool store-credentials macrar`. It takes an
   API key from App Store Connect › Users and Access › Integrations, or an app-specific password from account.apple.com.

For each release:

1. Change `VERSION` and `CHANGELOG.md`, and commit.
2. Tag the commit: `git tag -a v1.2.3 -m "MacRAR 1.2.3"`
3. Run `./scripts/release.sh`. It ends with the commands that publish the result on GitHub and update the
   Homebrew cask in [waagbo/homebrew-tap](https://github.com/waagbo/homebrew-tap).

`./scripts/release.sh --unsigned` makes an image without any of that, only to see how it looks.
`scripts/dmg-layout.swift` draws its background and places the icons.
