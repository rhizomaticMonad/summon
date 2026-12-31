#!/usr/bin/env bash
set -euo pipefail

# One-command release helper for Summon.
# Usage:
#   ./scripts/release.sh 0.2.0
#   ./scripts/release.sh 0.2.0 --notarize   # optional, once you have a Developer ID cert

VERSION="${1:-}"
NOTARIZE="${2:-}"
if [ -z "$VERSION" ]; then
  echo "usage: $0 <version> [--notarize]" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TAP_DIR="${TAP_DIR:-/opt/homebrew/Library/Taps/rhizomaticmonad/homebrew-tap}"
TAG="v${VERSION}"

cd "$ROOT"

echo "Bumping version to ${VERSION}..."
sed -i '' -E "s/^([[:space:]]*version: \")[^\"]+(\")/\1${VERSION}\2/" package.blood
sed -i '' "s/^VERSION=\".*\"/VERSION=\"${VERSION}\"/" build.sh
sed -i '' -E "s/stdout_str\(\"summon [^\"]+\\\\n\"\)/stdout_str(\"summon ${VERSION}\\\\n\")/" src/main.blood
sed -i '' -E "s/^(  version \")[^\"]+(\")/\1${VERSION}\2/" packaging/summon.cask.rb
sed -i '' -E "s/Summon-[0-9]+\.[0-9]+\.[0-9]+-macos-arm64\.zip/Summon-${VERSION}-macos-arm64.zip/g" README.md

echo "Running tests, typecheck, and lint..."
blood test && blood check && blood lint

echo "Committing and tagging ${TAG}..."
git add package.blood build.sh src/main.blood packaging/summon.cask.rb README.md
git commit -m "Release ${TAG}"
git push origin main
git tag "$TAG"
git push origin "$TAG"
REV="$(git rev-parse HEAD)"

if [ -f "$TAP_DIR/Formula/summon.rb" ]; then
  echo "Updating Homebrew Formula in ${TAP_DIR}..."
  python3 - "$TAP_DIR/Formula/summon.rb" "$TAG" "$REV" << 'PY'
import re, sys
path, tag, rev = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path).read()
s = re.sub(r'tag:\s+"[^"]+"', f'tag:      "{tag}"', s)
s = re.sub(r'revision:\s+"[^"]+"', f'revision: "{rev}"', s)
open(path, "w").write(s)
PY
  (cd "$TAP_DIR" && git add Formula/summon.rb && git commit -m "Bump Summon to ${TAG}" && git push)
fi

if [ "$NOTARIZE" = "--notarize" ]; then
  echo "Optional Developer ID notarization hook:"
  echo "  1. APP_BUNDLE=.build/Summon.app SIGN_ID=\"Developer ID Application: ...\" ./build.sh --package"
  echo "  2. xcrun notarytool submit .build/Summon-${VERSION}-macos-arm64.zip --keychain-profile summon --wait"
  echo "  3. xcrun stapler staple .build/Summon.app && ditto -c -k --norsrc --keepParent .build/Summon.app .build/Summon-${VERSION}-macos-arm64.zip"
  echo "  4. gh release create ${TAG} .build/Summon-${VERSION}-macos-arm64.zip --title \"Summon ${TAG}\""
  echo "  5. Update sha256 in Casks/summon.rb and push to homebrew-tap"
fi

echo ""
echo "Released Summon ${TAG} (${REV})."
echo "Upgrade locally with:"
echo "  brew upgrade summon && brew services restart summon"
