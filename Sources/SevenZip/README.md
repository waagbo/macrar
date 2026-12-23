# 7-Zip source

`7zip/` holds the parts of [7-Zip](https://7-zip.org) 26.06 by Igor Pavlov that read and write 7z
archives, and its Zstandard decoder. The files are unmodified copies from https://github.com/ip7z/7zip, tag 26.06
(SHA-256 of the tag's tar.gz: 63bbf0ede83e4286ec8a2905ed732a12acc36dd4771984d870b054240ce761fa).

They are under the GNU LGPL 2.1 or later, apart from files marked as public domain, `C/ZstdDec.c`
(BSD 3-Clause, with code by Facebook) and `C/Xxh64.c` (BSD 2-Clause, with code by Yann Collet).
See `7zip/DOC/License.txt` and `7zip/DOC/copying.txt`. 7-Zip's RAR code, which has extra
restrictions, isn't included.

`bridge.cpp`, `zstd.c` and `include/SevenZip.h` belong to MacRAR. They wrap the engine in a small C interface.
