#!/bin/bash
# SPDX-FileCopyrightText: 2026 Vidar Waagbø
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds build/MacRAR.app, signed to run on this Mac. Give a folder to build it there instead.
# With SIGN_IDENTITY, it signs with that certificate. See release.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

# The only place the version is written. macOS wants plain numbers, without a part such as -beta.1.
VERSION=$(cat VERSION)
[[ $VERSION =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ ]] || { echo "VERSION isn't a semantic version: $VERSION" >&2; exit 1; }

swift build -c release --product MacRAR
swift build -c release --product FinderMenu
BIN=$(swift build -c release --show-bin-path)
OUT=${1:-$PWD/build}
APP=$OUT/MacRAR.app
NEW=$OUT/new/MacRAR.app # put together here, so a failed build leaves the last good one alone
MENU=$NEW/Contents/PlugIns/FinderMenu.appex
rm -rf "$OUT/new" "$OUT/AppIcon.iconset"
mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources/Licences" "$MENU/Contents/MacOS"
cp "$BIN/MacRAR" "$NEW/Contents/MacOS/MacRAR"
cp scripts/Info.plist "$NEW/Contents/Info.plist"
cp "$BIN/FinderMenu" "$MENU/Contents/MacOS/FinderMenu"
cp scripts/FinderMenu-Info.plist "$MENU/Contents/Info.plist"
for plist in "$NEW" "$MENU"; do
    plutil -replace CFBundleShortVersionString -string "$VERSION" "$plist/Contents/Info.plist"
    plutil -replace CFBundleVersion -string "${VERSION%%-*}" "$plist/Contents/Info.plist"
done
cp LICENSE "$NEW/Contents/Resources/Licences/MacRAR (GNU GPL).txt"
cp UNRAR-EXCEPTION.txt "$NEW/Contents/Resources/Licences/MacRAR (UnRAR exception).txt"
cp Sources/UnRAR/unrar/license.txt "$NEW/Contents/Resources/Licences/UnRAR.txt"
cp Sources/UnRAR/unrar/acknow.txt "$NEW/Contents/Resources/Licences/UnRAR acknowledgments.txt"
cp Sources/SevenZip/7zip/DOC/License.txt "$NEW/Contents/Resources/Licences/7-Zip.txt"
cp Sources/SevenZip/7zip/DOC/copying.txt "$NEW/Contents/Resources/Licences/GNU LGPL.txt"
swift scripts/make-icon.swift Design/logo.png "$OUT/AppIcon.iconset"
iconutil -c icns "$OUT/AppIcon.iconset" -o "$NEW/Contents/Resources/AppIcon.icns"
rm -rf "$OUT/AppIcon.iconset"
plutil -lint -s "$NEW/Contents/Info.plist" "$MENU/Contents/Info.plist"
SIGN=(--force --sign "${SIGN_IDENTITY:--}" --options runtime)
[[ ${SIGN_IDENTITY:--} == - ]] || SIGN+=(--timestamp)
# Finder only loads extensions that are sandboxed.
codesign "${SIGN[@]}" --entitlements scripts/FinderMenu.entitlements "$MENU"
codesign "${SIGN[@]}" "$NEW"
codesign --verify --strict --deep "$NEW"
rm -rf "$APP"
mv "$NEW" "$APP"
rmdir "$OUT/new"
echo "Built $APP $VERSION"
