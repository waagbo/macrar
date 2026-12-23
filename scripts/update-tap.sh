#!/bin/bash
# SPDX-FileCopyrightText: 2026 Vidar Waagbø
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Points the Homebrew cask in waagbo/homebrew-tap at the version in VERSION. Run it after publishing the release.
#   scripts/update-tap.sh            changes the cask on GitHub
#   scripts/update-tap.sh --dry-run  only shows the new cask
set -euo pipefail
cd "$(dirname "$0")/.."
export GH_HOST=github.com

VERSION=$(cat VERSION)
FILE=repos/waagbo/homebrew-tap/contents/Casks/macrar.rb
fail() { echo "$1" >&2; exit 1; }
[[ $# == 0 || $* == --dry-run ]] || fail "Usage: scripts/update-tap.sh [--dry-run]"

# The checksum of what people really download, as GitHub reports it
SHA=$(gh api "repos/waagbo/macrar/releases/tags/v$VERSION" --jq ".assets[] | select(.name == \"MacRAR-$VERSION.dmg\") | .digest") ||
    fail "There's no release v$VERSION on GitHub yet."
SHA=${SHA#sha256:}
[[ $SHA =~ ^[0-9a-f]{64}$ ]] || fail "The release v$VERSION has no MacRAR-$VERSION.dmg with a checksum."

OLD=$(gh api "$FILE" --jq .content | base64 -d)
NEW=$(sed -E "s/^  version \".*\"$/  version \"$VERSION\"/; s/^  sha256 \".*\"$/  sha256 \"$SHA\"/" <<< "$OLD")
grep -qxF "  version \"$VERSION\"" <<< "$NEW" && grep -qxF "  sha256 \"$SHA\"" <<< "$NEW" || fail "The cask doesn't look as expected. Change it by hand."
[[ ${1:-} != --dry-run ]] || { echo "$NEW"; exit; }
[[ $NEW != "$OLD" ]] || { echo "The cask already has MacRAR $VERSION."; exit; }
gh api -X PUT "$FILE" -f message="Update MacRAR to $VERSION" -f content="$(base64 <<< "$NEW")" \
    -f sha="$(gh api "$FILE" --jq .sha)" --jq .commit.html_url
