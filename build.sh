#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="${APP_BUNDLE:-/Applications/Summon.app}"
SHERPA_LIB="$ROOT/vendor/lib"
BLOOD="${BLOOD:-$HOME/.local/bin/blood}"
if [ ! -x "$BLOOD" ]; then
  BLOOD="$(command -v blood || true)"
fi
if [ -z "$BLOOD" ] || [ ! -x "$BLOOD" ]; then
  echo "ERROR: blood compiler not found" >&2
  exit 1
fi

VERSION="0.3.0"
SHERPA_VERSION="2.0.4"
SHERPA_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/v${SHERPA_VERSION}/sherpa-onnx-v${SHERPA_VERSION}-osx-arm64-shared-no-tts-lib.tar.bz2"
SHERPA_SHA256="2862e2cbd00c5a94e1a939b48f56b9d15f3a7361535e63deb92937d1928539b5"
PACKAGE=0
for arg in "$@"; do
  case "$arg" in
    --package) PACKAGE=1 ;;
  esac
done

BUILD_DIR="$ROOT/.build"
mkdir -p "$BUILD_DIR"

if [ ! -f "$SHERPA_LIB/libsherpa-onnx-c-api.dylib" ] || [ ! -f "$SHERPA_LIB/libonnxruntime.dylib" ]; then
  echo "Downloading sherpa-onnx v${SHERPA_VERSION} libraries..."
  TMP_SHERPA="$BUILD_DIR/sherpa-onnx.tar.bz2"
  curl -fsSL "$SHERPA_URL" -o "$TMP_SHERPA"
  GOT_SHA="$(shasum -a 256 "$TMP_SHERPA" | awk '{print $1}')"
  if [ "$GOT_SHA" != "$SHERPA_SHA256" ]; then
    rm -f "$TMP_SHERPA"
    echo "ERROR: sherpa-onnx checksum mismatch (got $GOT_SHA, want $SHERPA_SHA256)" >&2
    exit 1
  fi
  rm -rf "$BUILD_DIR/sherpa_extract"
  mkdir -p "$BUILD_DIR/sherpa_extract" "$SHERPA_LIB"
  tar -xjf "$TMP_SHERPA" -C "$BUILD_DIR/sherpa_extract"
  cp "$BUILD_DIR/sherpa_extract"/*/lib/libsherpa-onnx-c-api.dylib "$SHERPA_LIB/"
  cp "$BUILD_DIR/sherpa_extract"/*/lib/libonnxruntime.dylib "$SHERPA_LIB/"
  rm -rf "$TMP_SHERPA" "$BUILD_DIR/sherpa_extract"
fi

if [ ! -f "$ROOT/assets/AppIcon.icns" ] || [ "$ROOT/scripts/gen_icon.m" -nt "$ROOT/assets/AppIcon.icns" ]; then
  echo "Generating Summon app icon..."
  mkdir -p "$ROOT/assets"
  clang -O2 -fobjc-arc -framework AppKit -framework CoreGraphics -framework Foundation \
    "$ROOT/scripts/gen_icon.m" -o "$BUILD_DIR/gen_icon"
  rm -rf "$BUILD_DIR/AppIcon.iconset"
  "$BUILD_DIR/gen_icon" "$BUILD_DIR/AppIcon.iconset" "$ROOT/assets/icon_1024.png"
  iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$ROOT/assets/AppIcon.icns"
fi

echo "Testing Summon (Blood)..."
(cd "$ROOT" && "$BLOOD" test)

echo "Checking Summon (Blood)..."
(cd "$ROOT" && "$BLOOD" check)

echo "Linting Summon (Blood)..."
(cd "$ROOT" && "$BLOOD" lint)

echo "Building Summon (Blood + ObjC/C/Metal host)..."
(cd "$ROOT" && "$BLOOD" build summon.main -o "$BUILD_DIR/Summon")

echo "Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Frameworks" "$APP_BUNDLE/Contents/Resources"

cp "$BUILD_DIR/Summon" "$APP_BUNDLE/Contents/MacOS/Summon"
chmod +x "$APP_BUNDLE/Contents/MacOS/Summon"

cp "$SHERPA_LIB/libsherpa-onnx-c-api.dylib" "$APP_BUNDLE/Contents/Frameworks/"
cp "$SHERPA_LIB/libonnxruntime.dylib" "$APP_BUNDLE/Contents/Frameworks/"
chmod 755 "$APP_BUNDLE/Contents/Frameworks/"*.dylib
install_name_tool -add_rpath @loader_path "$APP_BUNDLE/Contents/Frameworks/libsherpa-onnx-c-api.dylib" 2>/dev/null || true

cp "$ROOT/assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

cat > "$APP_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>Summon</string>
  <key>CFBundleExecutable</key><string>Summon</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>com.rhizomaticmonad.summon</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Summon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>4</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Summon listens only while your trigger key is active to switch immediately to the app or window you name. Audio stays on your Mac.</string>
  <key>NSAccessibilityUsageDescription</key><string>Summon uses Accessibility to detect your trigger key globally and raise matching open windows immediately.</string>
</dict>
</plist>
EOF

SIGN_ID="${SIGN_ID:-}"
if [ -n "$SIGN_ID" ] && security find-identity -v -p codesigning | grep -q "$SIGN_ID"; then
  echo "Signing $APP_BUNDLE with identity $SIGN_ID..."
  codesign --force --sign "$SIGN_ID" "$APP_BUNDLE/Contents/Frameworks/libonnxruntime.dylib"
  codesign --force --sign "$SIGN_ID" "$APP_BUNDLE/Contents/Frameworks/libsherpa-onnx-c-api.dylib"
  codesign --force --sign "$SIGN_ID" "$APP_BUNDLE"
else
  echo "Ad-hoc signing $APP_BUNDLE..."
  codesign --force --sign - "$APP_BUNDLE/Contents/Frameworks/libonnxruntime.dylib"
  codesign --force --sign - "$APP_BUNDLE/Contents/Frameworks/libsherpa-onnx-c-api.dylib"
  codesign --force --sign - "$APP_BUNDLE"
fi
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Verifying linkage..."
LINK_OUT="$(otool -L "$APP_BUNDLE/Contents/MacOS/Summon")"
echo "$LINK_OUT"
if echo "$LINK_OUT" | grep -qi "libswift"; then
  echo "ERROR: Unexpected Swift runtime linkage detected!" >&2
  exit 1
fi
echo "OK: Zero Swift runtime linkage."

if [ "$PACKAGE" -eq 1 ]; then
  ZIP_PATH="$BUILD_DIR/Summon-${VERSION}-macos-arm64.zip"
  rm -f "$ZIP_PATH"
  echo "Packaging $ZIP_PATH..."
  COPYFILE_DISABLE=1 ditto -c -k --norsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
  if unzip -l "$ZIP_PATH" | grep -q "/\._"; then
    echo "ERROR: AppleDouble ._* entries found in $ZIP_PATH" >&2
    exit 1
  fi
  rm -rf "$BUILD_DIR/zip_verify"
  mkdir -p "$BUILD_DIR/zip_verify"
  unzip -q "$ZIP_PATH" -d "$BUILD_DIR/zip_verify"
  codesign --verify --deep --strict "$BUILD_DIR/zip_verify/Summon.app"
  rm -rf "$BUILD_DIR/zip_verify"
  SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
  echo "ZIP: $ZIP_PATH"
  echo "SIZE: $(du -h "$ZIP_PATH" | awk '{print $1}')"
  echo "SHA256: $SHA"
fi

echo "Done: $APP_BUNDLE"
