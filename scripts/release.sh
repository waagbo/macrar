#!/bin/bash
# SPDX-FileCopyrightText: 2026 Vidar Waagbø
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Makes build/release/MacRAR-<version>.dmg.
#   scripts/release.sh             signs it and has Apple check it, so it opens on any Mac
#   scripts/release.sh --unsigned  only to see how the disk image looks
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(cat VERSION)
OUT=$PWD/build/release
DMG=$OUT/MacRAR-$VERSION.dmg
PROFILE=${NOTARY_PROFILE:-macrar}
fail() { echo "$1" >&2; exit 1; }

case ${1:-} in
--unsigned) SIGN_IDENTITY=- ;;
"")
    # The GPL promises people the source of exactly what they download.
    [[ -z $(git status --porcelain) ]] || fail "Commit your changes first, so the release matches the source."
    [[ $(git rev-parse -q --verify "v$VERSION^{commit}" || true) == "$(git rev-parse HEAD)" ]] ||
        fail "Tag this commit first: git tag -a v$VERSION -m \"MacRAR $VERSION\""
    grep -q "^## $VERSION " CHANGELOG.md || fail "CHANGELOG.md says nothing about $VERSION."
    if [[ -z ${SIGN_IDENTITY:-} ]]; then
        SIGN_IDENTITY=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | sort -u)
        [[ -n $SIGN_IDENTITY ]] || fail "There's no Developer ID Application certificate. Make one in Xcode › Settings › Accounts › Manage Certificates."
        [[ $SIGN_IDENTITY != *$'\n'* ]] || fail "Choose a certificate with SIGN_IDENTITY:"$'\n'"$SIGN_IDENTITY"
    fi
    xcrun notarytool history --keychain-profile "$PROFILE" > /dev/null 2>&1 ||
        fail "Can't sign in to Apple's notarization service. Run: xcrun notarytool store-credentials $PROFILE"
    ;;
*) fail "Usage: scripts/release.sh [--unsigned]" ;;
esac
export SIGN_IDENTITY
[[ ! -e /Volumes/MacRAR ]] || fail "Eject the MacRAR disk first."

# Not inside the home folder, because a disk image remembers where it was made.
WORK=$(mktemp -d /tmp/macrar-release.XXXXXX)
VOLUME=
cleanup() {
    [[ -z $VOLUME ]] || hdiutil detach -quiet -force "$VOLUME" || true
    rm -rf "$WORK"
}
trap cleanup EXIT

notarize() {
    echo "Waiting for Apple to check $(basename "$1")…"
    local answer id status
    answer=$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format json) || true
    id=$(plutil -extract id raw - <<< "$answer" 2> /dev/null) || fail "Apple's service didn't answer as expected: $answer"
    status=$(plutil -extract status raw - <<< "$answer" 2> /dev/null) || status=unknown
    [[ $status == Accepted ]] && return
    xcrun notarytool log "$id" --keychain-profile "$PROFILE" >&2 || true
    fail "Apple didn't accept $(basename "$1"): $status"
}

./scripts/build-app.sh "$WORK"
APP=$WORK/MacRAR.app
if [[ $SIGN_IDENTITY != - ]]; then
    # The app gets its own approval attached, so it opens without a connection after it's copied from the disk image.
    ditto -c -k --keepParent "$APP" "$WORK/MacRAR.zip"
    notarize "$WORK/MacRAR.zip"
    xcrun stapler staple -q "$APP"
fi

hdiutil create -quiet -size "$(($(du -sm "$APP" | cut -f1) + 20))m" -fs APFS -volname MacRAR "$WORK/new.dmg"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint /Volumes/MacRAR "$WORK/new.dmg"
VOLUME=/Volumes/MacRAR
ditto "$APP" "$VOLUME/MacRAR.app"
ln -s /Applications "$VOLUME/Applications"
swift scripts/dmg-layout.swift "$VOLUME"
rm -rf "$VOLUME/.fseventsd"
hdiutil detach -quiet "$VOLUME"
VOLUME=
mkdir -p "$OUT"
rm -f "$DMG"
hdiutil convert -quiet "$WORK/new.dmg" -format ULFO -o "$DMG"

if [[ $SIGN_IDENTITY == - ]]; then
    echo "Made $DMG to look at. Other Macs won't open the app in it."
    exit
fi
codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG"
notarize "$DMG"
xcrun stapler staple -q "$DMG"
# What a Mac that downloads it will ask
spctl --assess --type execute "$APP"
spctl --assess --type open --context context:primary-signature "$DMG"

awk -v version="$VERSION" '/^## /{ on = $2 == version; next } on' CHANGELOG.md > "$OUT/notes.md"
echo "Made $DMG"
shasum -a 256 "$DMG" | cut -d' ' -f1
echo "To publish it:"
echo "  git push origin main v$VERSION"
echo "  gh release create v$VERSION \"$DMG\" --verify-tag --title \"MacRAR $VERSION\" --notes-file \"$OUT/notes.md\""
echo "  scripts/update-tap.sh"
