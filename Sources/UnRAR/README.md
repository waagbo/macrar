# UnRAR source

`unrar/` holds the source of [UnRAR](https://www.rarlab.com/rar_add.htm) 7.30 by Alexander Roshal, which opens RAR
archives. The files are unmodified copies from https://www.rarlab.com/rar/unrarsrc-7.3.3.tar.gz
(SHA-256: d4221a218c58be33154e0aba4249b6f5eb022e9f72fa7ba3d61906f63be8c970). Only the project files for Visual Studio
are left out.

They have a licence of their own, `unrar/license.txt`, which isn't the GNU GPL. Its paragraph 2 says:

> UnRAR source code may be used in any software to handle RAR archives without limitations free of charge, but cannot be
> used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is proprietary.
> Distribution of modified UnRAR source code in separate form or as a part of other software is permitted, provided that
> full text of this paragraph, starting from "UnRAR source code" words, is included in license, or in documentation if
> license is not available, and in source code comments of resulting package.

So MacRAR only opens archives with it. `UNRAR-EXCEPTION.txt` in the top folder lets MacRAR, which is under the GNU GPL, be
combined with it. `unrar/acknow.txt` lists the work of others that UnRAR builds on.

`bridge.cpp` and `include/UnRAR.h` belong to MacRAR. They wrap UnRAR's library interface in a small C one.
