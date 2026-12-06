#!/usr/bin/env bash
# Decide what a release ships, and bump Info.plist when it has to.
#
#   next-version.sh <patch|minor|major> <cask-file>
#
# The version in Info.plist is released when its tag v<version> exists and the
# cask already points at it: then it bumps (CFBundleShortVersionString by the
# given part, CFBundleVersion by one) and prints the new version. Otherwise it
# changes nothing and prints the current one: a version bumped by hand, or a
# run that failed partway (tag published, cask not bumped), is released as is,
# so running the workflow again finishes it instead of skipping a version.
# Needs the tags fetched. Never commits; the caller does.
set -euo pipefail
cd "$(dirname "$0")/.."

PLIST=shells/mac/Sources/AbraShell/Info.plist
part=${1:?usage: next-version.sh <patch|minor|major> <cask-file>}
cask_file=${2:?usage: next-version.sh <patch|minor|major> <cask-file>}

current=$(plutil -extract CFBundleShortVersionString raw "$PLIST")
build=$(plutil -extract CFBundleVersion raw "$PLIST")
cask=$(sed -nE 's/^  version "(.*)"/\1/p' "$cask_file")

[[ $current =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] \
    || { echo "!! Info.plist version '$current' is not X.Y.Z" >&2; exit 1; }
major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[3]}
[[ $build =~ ^[0-9]+$ ]] || { echo "!! CFBundleVersion '$build' is not a number" >&2; exit 1; }

if ! git rev-parse -q --verify "refs/tags/v$current" >/dev/null || [[ $cask != "$current" ]]; then
    echo "$current"
    exit 0
fi

case $part in
    patch) patch=$((patch + 1)) ;;
    minor) minor=$((minor + 1)) patch=0 ;;
    major) major=$((major + 1)) minor=0 patch=0 ;;
    *) echo "!! bump must be patch, minor or major, not '$part'" >&2; exit 1 ;;
esac
next="$major.$minor.$patch"
plutil -replace CFBundleShortVersionString -string "$next" "$PLIST"
plutil -replace CFBundleVersion -string "$((build + 1))" "$PLIST"
echo "$next"
