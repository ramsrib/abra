#!/usr/bin/env bash
# abra release — the whole pipeline, atomically:
#   build → sign → notarize → staple → zip → GitHub release → tap sha/version bump
# Fails loudly at any step; never leaves the release asset and the cask out of sync.
# Needs: NOTARY_* (from .env on a Mac, see .env.example; from secrets in CI),
# a Developer ID identity in the keychain, gh authenticated, a tap checkout
# ($TAP, default ~/Projects/active/homebrew-tap).
# VERIFY=1 stops after the signed, notarized zip: nothing published, no tag,
# no cask bump (the workflow's verify mode; a test after renewing secrets).
# Runs from a Mac or from .github/workflows/release.yml.
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -z $(git status --porcelain) ]] || { echo "!! working tree not clean"; exit 1; }
if [[ -f .env ]]; then set -a; source ./.env; set +a; fi
KEY="${NOTARY_KEY_PATH/#\~/$HOME}"
[[ -f $KEY ]] || { echo "!! notary key missing: $KEY"; exit 1; }

VERSION=$(plutil -extract CFBundleShortVersionString raw shells/mac/Sources/AbraShell/Info.plist)
echo "== releasing abra $VERSION"

# Never publish an ad-hoc build: it would install as a different app.
grep -q '"Developer ID Application' <<<"$(security find-identity -v -p codesigning)" \
    || { echo "!! no Developer ID Application identity in the keychain"; exit 1; }

TAP="${TAP:-$HOME/Projects/active/homebrew-tap}"
ZIP_NAME="Abra-$VERSION-darwin-arm64.zip"  # MLX engine is Apple Silicon-only

bump_cask() {  # point the cask at v$VERSION's zip, whose sha256 is $1, and push
    sed -i '' \
        -e "s/^  version \".*\"/  version \"$VERSION\"/" \
        -e "s/^  sha256 \".*\"/  sha256 \"$1\"/" \
        -e 's/^  depends_on macos: :ventura/  depends_on macos: :sonoma/' \
        -e 's/(~700MB)/(~2.3GB)/' \
        "$TAP/Casks/abra.rb"
    (cd "$TAP" && brew style Casks/abra.rb \
        && git add Casks/abra.rb && git commit -m "abra $VERSION" && git push)
    echo "== released v$VERSION"
    echo "   asset: $ZIP_NAME  sha256: $1"
    echo "   cask bumped and pushed — brew users get it on next brew update"
}

state=""
if [[ ${VERIFY:-} != 1 ]]; then
    [[ -f "$TAP/Casks/abra.rb" ]] || { echo "!! tap cask missing: $TAP/Casks/abra.rb"; exit 1; }
    state=$(gh release view "v$VERSION" --json isDraft \
        --jq 'if .isDraft then "draft" else "published" end' 2>/dev/null || true)
fi

# A published release can't be changed (immutable releases), so a run that
# stopped after publishing finishes the cask from the zip GitHub serves.
if [[ $state == published ]]; then
    SHA=$(gh release view "v$VERSION" --json assets \
        --jq ".assets[] | select(.name == \"$ZIP_NAME\") | .digest" | sed 's/^sha256://')
    [[ $SHA =~ ^[0-9a-f]{64}$ ]] || { echo "!! v$VERSION is published without $ZIP_NAME"; exit 1; }
    echo "== v$VERSION is already published: finishing the cask"
    bump_cask "$SHA"
    exit 0
fi

make app

mkdir -p dist
ditto -c -k --keepParent /Applications/Abra.app dist/Abra-notarize.zip
xcrun notarytool submit dist/Abra-notarize.zip \
    --key "$KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" \
    --wait | tee /tmp/abra-notary.log
grep -q "status: Accepted" /tmp/abra-notary.log || { echo "!! notarization rejected"; exit 1; }
xcrun stapler staple /Applications/Abra.app
rm dist/Abra-notarize.zip

ZIP="dist/$ZIP_NAME"
ditto -c -k --keepParent /Applications/Abra.app "$ZIP"
SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)

if [[ ${VERIFY:-} == 1 ]]; then
    echo "== verified v$VERSION: signed, notarized, stapled; nothing published"
    echo "   $ZIP  sha256: $SHA"
    exit 0
fi

NOTES="Signed and notarized Abra.app.

Install: \`brew install ramsrib/tap/abra\` — or download the zip, drag Abra.app
to /Applications, and set up the engine per the README."
# Upload to a draft, then publish in a request of its own: GitHub makes the tag
# at publish, with the zip already attached. A draft is what a failed upload
# left behind: start it over. If the publish answer is lost, a rerun finds the
# release published and only bumps the cask.
[[ $state != draft ]] || gh release delete "v$VERSION" --yes
gh release create "v$VERSION" "$ZIP" --draft --target "$(git rev-parse HEAD)" \
    --title "abra $VERSION" --notes "$NOTES"
gh release edit "v$VERSION" --draft=false

bump_cask "$SHA"
