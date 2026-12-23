# Torrent7z's compressor

Torrent7z archives have to be the same down to the last byte, so they need the encoder the original was built with. Newer
versions of 7-Zip make other bytes from the same data.

`lzma465/` holds the LZMA encoder from 7-Zip 4.65 by Igor Pavlov, who has placed these files in the public domain. They
are unmodified copies of `src/c` in the source of Torrent7z 0.9.2beta, https://github.com/tikki/t7z, commit 579d8739a637.

Everything else here belongs to MacRAR:

- `packer.c` runs the encoder with Torrent7z's settings and has a small C interface, `include/Torrent7z.h`.
- `programs.h` is the BCJ2 filter for programs. It's a rewrite of the one in 7-Zip 4.65, which is under the GNU LGPL 2.1 or later.
- `threads/Threads.h` replaces 7-Zip's file of that name, which only works on Windows.
- `names.h` renames the encoder's functions, because `../SevenZip` has a newer version of the same ones.

`../ArchiveKit/Torrent7z.swift` sorts the files, puts the archive together and signs it.
