#!/bin/bash
# SPDX-FileCopyrightText: 2026 Vidar Waagbø
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Makes the archives in TestArchives. Needs RARLAB's rar, 7-Zip's own 7zz in $SEVENZIP, zstd and lz4
# (the point is that another program made them, not MacRAR).
set -euo pipefail
cd "$(dirname "$0")/.."
RAR=${RAR:-rar} SEVENZIP=${SEVENZIP:-7zz} PASSWORD=macrar
OUT=$PWD/TestArchives
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$OUT" "$WORK/Holiday/Photos"
cd "$WORK"
printf 'Pack the tent.\nBring blåbær.\n' > Holiday/notes.txt
printf 'day,plan\n1,hike\n2,rest\n' > Holiday/plan.csv
# Noise can't be compressed, so the sets really do get split.
python3 -I -c 'import random,sys
r = random.Random(730)
for name, size in (("beach", 150000), ("mountain", 110000)):
    open(f"Holiday/Photos/{name}.bin", "wb").write(r.randbytes(size))'
ln -s notes.txt Holiday/link
chmod 755 Holiday/plan.csv

rar() { command "$RAR" "$@" > /dev/null; }
common=(a -cfg- -idc -y -r -ol)
rar "${common[@]}" -v100k Parts.rar Holiday
# rar 7 only makes .partN.rar names, so these are renamed to the scheme used before RAR 3.
rar "${common[@]}" -v100k Old.rar Holiday
mv Old.part1.rar OldStyle.rar; mv Old.part2.rar OldStyle.r00; mv Old.part3.rar OldStyle.r01
printf '%s\n' $PASSWORD | rar "${common[@]}" -p Password.rar Holiday
printf '%s\n' $PASSWORD | rar "${common[@]}" -hp PasswordHiddenNames.rar Holiday
rar "${common[@]}" -rr10p NeedsRepair.rar Holiday
# Overwrite part of the middle. The recovery data can put it right.
printf 'damage%.0s' {1..60} | dd of=NeedsRepair.rar bs=1 seek=120000 conv=notrunc 2> /dev/null

# One file under three names: the second is stored as a copy of the first, the third as a hard link to it.
mkdir Links
python3 -I -c 'import random; open("Links/original.bin", "wb").write(random.Random(3).randbytes(20000))'
cp Links/original.bin Links/copy.bin
ln Links/original.bin "Links/hard link.bin"
printf 'Links/original.bin\nLinks/copy.bin\nLinks/hard link.bin\n' > links.lst
printf 'Three names,\none file. Blåbær!' > comment.txt
rar a -cfg- -idc -y -ds -oh -oi1:0 -scfl -scfc -zcomment.txt Links.rar @links.lst

z() { "$SEVENZIP" a -bso0 -bsp0 -snl "$@"; }
z Plain.7z Holiday
z -v100k Parts.7z Holiday
z -p$PASSWORD Password.7z Holiday
z -p$PASSWORD -mhe=on PasswordHiddenNames.7z Holiday
z -ms=off -mx=1 -p$PASSWORD PasswordNotSolid.7z Holiday

COPYFILE_DISABLE=1 tar --format ustar --uid 0 --gid 0 --numeric-owner -cf Plain.tar Holiday
zstd -q -19 --check Plain.tar -o Plain.tar.zst
lz4 -q -9 Plain.tar Plain.tar.lz4
zstd -q Holiday/notes.txt -o notes.txt.zst
lz4 -q Holiday/notes.txt notes.txt.lz4

rm -f "$OUT"/*.zst "$OUT"/*.lz4 "$OUT"/*.rar "$OUT"/*.r[0-9]* "$OUT"/*.7z*
mv ./*.rar ./*.r[0-9]* ./*.7z* ./*.zst ./*.lz4 "$OUT"
ls -l "$OUT"
