# Test archives

Every archive but `Links.rar` holds the same small `Holiday` folder. The password is always `macrar`.

| File | What to try |
|---|---|
| `Parts.part1.rar` to `part3` | A set split the current way. Any part opens it. |
| `OldStyle.rar`, `.r00`, `.r01` | A set with the old names. Any part opens it. |
| `NeedsRepair.rar` | Test reports damage. Repair saves a working copy, using its recovery data. |
| `Password.rar` | Shows its names, but asks for the password to extract. |
| `PasswordHiddenNames.rar` | Asks for the password before it shows anything. |
| `Links.rar` | One file under three names, stored once. It also has a comment. |
| `Plain.7z` | An ordinary 7z. |
| `Parts.7z.001` to `.003` | A split 7z. Any part opens it. |
| `Password.7z`, `PasswordNotSolid.7z` | Show their names, but ask for the password to extract. |
| `PasswordHiddenNames.7z` | Asks for the password before it shows anything. |
| `Plain.tar.zst`, `Plain.tar.lz4` | TARs packed with Zstandard and LZ4. They open but can't be changed. |
| `notes.txt.zst`, `notes.txt.lz4` | Single packed files. |

`rar` 7 made the RARs, 7-Zip's own `7zz` the 7z files, and the official `zstd` and `lz4` the rest. Newer `rar` versions can't write
the RAR 4 format, so `OldStyle` has the old names around today's format.

`scripts/make-test-archives.sh` makes them again.
