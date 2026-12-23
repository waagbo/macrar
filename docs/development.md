# Developing MacRAR

## Build and test

    ./scripts/build-app.sh      # makes build/MacRAR.app
    swift test

You need Xcode, macOS 14 or later, and a Mac with Apple silicon. Intel Macs aren't supported.
This way, the app is signed for this Mac only.

To compare with the official programs too, set `SEVENZIP` to 7-Zip's `7zz` and `STREAMTOOLS` to a
folder with `zstd` and `lz4`.

From a terminal, `pluginkit -e use -i com.waagbo.macrar.FinderMenu` turns on the Finder menu.

`TestArchives` has split, damaged and password-protected archives to try things on. Its README lists them.

## Layout

- `Design`: the logo, made with an AI image generator. `scripts/make-icon.swift` turns it into the app icon.
- `docs`: this page and the README's pictures, which show made-up files
- `Sources/CArchive`: declarations for the libarchive that ships with macOS
- `Sources/SevenZip`: 7-Zip's 7z engine and Zstandard decoder, unchanged, and a small bridge to them
- `Sources/ArchiveKit`: listing, extracting, creating, changing, converting and searching archives
- `Sources/Common`: what the app and the Finder menu share
- `Sources/FinderMenu`: the Finder extension
- `Sources/MacRAR`: the app

## What reads which format

- **RAR**: RARLAB's `rar` and `unrar`, run as separate programs. Without them, libarchive reads ordinary RARs.
- **7z and Zstandard**: 7-Zip 26.06's own source by Igor Pavlov, under the GNU LGPL, with some parts under
  BSD licences or in the public domain. `Sources/SevenZip/README.md` has the origin and licences, and the app
  carries them too. The parts of 7-Zip that open RAR files have an extra restriction and aren't included.
- **LZ4**: MacRAR's own code, `Sources/ArchiveKit/LZ4.swift`
- **Everything else**: the libarchive in macOS, limited to what it has built in, so it never starts other programs

## RARLAB's tools

MacRAR looks for them in `~/Library/Application Support/MacRAR/RAR`, where its installer puts them,
and in the folders Homebrew, MacPorts and `/usr/local/bin` use. RARLAB doesn't sign them as a registered developer or
publish a checksum, so the installer can't check them beyond the secure connection to rarlab.com. It keeps
the "downloaded" mark on them, and macOS blocks them until the user allows `rar`. Passwords go to them through standard input.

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
