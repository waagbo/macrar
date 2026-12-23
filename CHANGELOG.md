# Changes

Versions follow [Semantic Versioning](https://semver.org).

## 0.5.0 (2026-12-23)

- Creates, recognizes and changes TorrentZip and Torrent7z archives, where the same files always give the same bytes
- Packs large files as ZIP or TAR without using as much memory as the files are big
- Won't convert an archive if two names in it differ only in capital letters and the disk can't have both. One of the files used to be lost.
- Explains the warning macOS shows about `rar` before downloading it

## 0.4.0 (2026-12-23)

- Opens every kind of RAR by itself, also with a password or in several parts. RARLAB's `rar` is only needed to create, change and repair them.
- Says so if macOS doesn't let it read a file, instead of calling the archive damaged
- Shows hidden files unless you turn that off in Settings
- Shows the size of all the parts of a split archive, not only the first
- Names the right part if one is missing from a split RAR with old-style names
- Opening RARs uses the UnRAR source by Alexander Roshal, so there is now an exception to the licence, in `UNRAR-EXCEPTION.txt`

## 0.3.1 (2026-12-23)

- Search lists the files in a split archive once, not once for every part
- The app's ID is now `com.waagbo.macrar`, so the Finder menu has to be turned on again

## 0.3.0 (2026-12-23)

The first public version.

- Opens, creates and changes ZIP, 7z and TAR archives, and RAR with RARLAB's own `rar`
- Opens Zstandard, LZ4, LZMA, ISO, CAB, XAR, CPIO, LHA, AR, DEB, RPM and self-extracting `.exe` files
- Passwords, split archives, testing, searching, converting and repairing
- A Finder menu with Extract to…, Extract Here and Extract to a named folder
- Can fetch and install RARLAB's `rar`, after showing its licence
