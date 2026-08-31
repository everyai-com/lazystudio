#!/bin/bash
# Build LazyStudio.app from the SwiftPM executable (no Xcode project required).
#
# Local/default build:
#   ./scripts/bundle.sh
# Developer ID release build (normally invoked by release.sh):
#   LAZYSTUDIO_SIGNING_MODE=release \
#   DEVELOPER_ID_APPLICATION='Developer ID Application: Example (TEAMID)' \
#   APP_VERSION=1.2.3 ./scripts/bundle.sh
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

SIGNING_MODE="${LAZYSTUDIO_SIGNING_MODE:-development}"
BUILD_ARCHS="${LAZYSTUDIO_BUILD_ARCHS:-universal}"
APP_VERSION="${APP_VERSION:-}"
APP_BUILD_NUMBER="${APP_BUILD_NUMBER:-}"
APP="$PROJECT_DIR/build/LazyStudio.app"

case "$SIGNING_MODE" in
  development|release) ;;
  *)
    echo "LAZYSTUDIO_SIGNING_MODE must be 'development' or 'release'." >&2
    exit 2
    ;;
esac

case "$BUILD_ARCHS" in
  universal)
    SWIFT_ARCH_ARGS=(--arch arm64 --arch x86_64)
    ;;
  native)
    # Bash 3.2 (the version shipped with macOS) treats expansion of an empty
    # array as an unbound variable under `set -u`. Passing the host architecture
    # explicitly keeps the development build native without that failure.
    SWIFT_ARCH_ARGS=(--arch "$(uname -m)")
    ;;
  arm64|x86_64)
    SWIFT_ARCH_ARGS=(--arch "$BUILD_ARCHS")
    ;;
  *)
    echo "LAZYSTUDIO_BUILD_ARCHS must be universal, native, arm64, or x86_64." >&2
    exit 2
    ;;
esac

if [[ -n "$APP_VERSION" && ! "$APP_VERSION" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]]; then
  echo "APP_VERSION must contain 2-4 numeric components (for example 1.2.3)." >&2
  exit 2
fi
if [[ -n "$APP_BUILD_NUMBER" && ! "$APP_BUILD_NUMBER" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
  echo "APP_BUILD_NUMBER must contain only digits and dots." >&2
  exit 2
fi

echo "Building LazyStudio ($BUILD_ARCHS)…"
swift build --configuration release "${SWIFT_ARCH_ARGS[@]}"
BIN_DIR="$(swift build --configuration release "${SWIFT_ARCH_ARGS[@]}" --show-bin-path)"
BINARY="$BIN_DIR/LazyStudio"
[[ -x "$BINARY" ]] || { echo "SwiftPM did not produce $BINARY" >&2; exit 1; }

if [[ "$BUILD_ARCHS" == "universal" ]]; then
  BINARY_ARCHS="$(lipo -archs "$BINARY")"
  [[ " $BINARY_ARCHS " == *" arm64 "* && " $BINARY_ARCHS " == *" x86_64 "* ]] || {
    echo "Expected a universal2 executable; found: $BINARY_ARCHS" >&2
    exit 1
  }
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/LazyStudio"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$PROJECT_DIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

if [[ -n "$APP_VERSION" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$APP/Contents/Info.plist"
fi
if [[ -n "$APP_BUILD_NUMBER" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD_NUMBER" "$APP/Contents/Info.plist"
elif [[ -n "$APP_VERSION" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_VERSION" "$APP/Contents/Info.plist"
fi

# Remove inherited quarantine/resource-fork metadata before signing. Do not
# mutate the bundle after this point: any mutation invalidates its signature.
xattr -cr "$APP"

if [[ "$SIGNING_MODE" == "release" ]]; then
  IDENTITY="${DEVELOPER_ID_APPLICATION:-}"
  [[ -n "$IDENTITY" ]] || {
    echo "DEVELOPER_ID_APPLICATION is required for a release build; refusing ad-hoc fallback." >&2
    exit 1
  }
  security find-identity -v -p codesigning | grep -Fq "\"$IDENTITY\"" || {
    echo "Developer ID identity is not available in the current keychain: $IDENTITY" >&2
    exit 1
  }
  SIGN_ARGS=(--force --options runtime --timestamp --sign "$IDENTITY")
  echo "Signing release with: $IDENTITY"
else
  IDENTITY="${LAZYSTUDIO_SIGNING_IDENTITY:--}"
  if [[ "$IDENTITY" == "-" ]]; then
    SIGN_ARGS=(--force --sign -)
    echo "Signing local development build ad-hoc (automatic updates disabled)."
  else
    security find-identity -v -p codesigning | grep -Fq "\"$IDENTITY\"" || {
      echo "Development signing identity is not available: $IDENTITY" >&2
      exit 1
    }
    SIGN_ARGS=(--force --options runtime --timestamp --sign "$IDENTITY")
    echo "Signing local development build with: $IDENTITY"
  fi
fi

codesign "${SIGN_ARGS[@]}" \
  --entitlements "$PROJECT_DIR/Resources/LazyStudio.entitlements" \
  "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "Built $APP"
echo "Architectures: $(lipo -archs "$APP/Contents/MacOS/LazyStudio")"
echo "Run: open '$APP'"
