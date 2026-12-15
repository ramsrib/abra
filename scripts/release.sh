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
if [[ ${VERIFY:-} != 1 ]]; then
    [[ -f "$TAP/Casks/abra.rb" ]] || { echo "!! tap cask missing: $TAP/Casks/abra.rb"; exit 1; }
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

ZIP="dist/Abra-$VERSION-darwin-arm64.zip"  # MLX engine is Apple Silicon-only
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
if gh release view "v$VERSION" >/dev/null 2>&1; then
    gh release upload "v$VERSION" "$ZIP" --clobber
else
    gh release create "v$VERSION" "$ZIP" --target "$(git rev-parse HEAD)" \
        --title "abra $VERSION" --notes "$NOTES"
fi

TAP="${TAP:-$HOME/Projects/active/homebrew-tap}"
sed -i '' \
    -e "s/^  version \".*\"/  version \"$VERSION\"/" \
    -e "s/^  sha256 \".*\"/  sha256 \"$SHA\"/" \
    -e 's/^  depends_on macos: :ventura/  depends_on macos: ">= :sonoma"/' \
    -e 's/(~700MB)/(~2.3GB)/' \
    "$TAP/Casks/abra.rb"
(cd "$TAP" && brew style Casks/abra.rb \
    && git add Casks/abra.rb && git commit -m "abra $VERSION" && git push)

echo "== released v$VERSION"
echo "   asset: Abra-$VERSION-darwin-arm64.zip  sha256: $SHA"
echo "   cask bumped and pushed — brew users get it on next brew update"
