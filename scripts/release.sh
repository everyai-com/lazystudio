#!/bin/bash
# Build, Developer ID sign, notarize, staple, verify, and publish a release.
# Usage: ./scripts/release.sh 1.2.3 "Release notes"
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

VERSION="${1:-}"
NOTES="${2:-}"
[[ -n "$VERSION" ]] || { echo "usage: release.sh <version> [notes]" >&2; exit 2; }
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){2,3}$ ]] || {
  echo "Version must contain 3-4 numeric components (for example 1.2.3)." >&2
  exit 2
}
NOTES="${NOTES:-LazyStudio $VERSION}"

IDENTITY="${DEVELOPER_ID_APPLICATION:-}"
NOTARY_PROFILE="${NOTARYTOOL_PROFILE:-}"
[[ -n "$IDENTITY" ]] || {
  echo "DEVELOPER_ID_APPLICATION must name an installed Developer ID Application identity." >&2
  exit 1
}
[[ -n "$NOTARY_PROFILE" ]] || {
  echo "NOTARYTOOL_PROFILE must name credentials saved with 'xcrun notarytool store-credentials'." >&2
  exit 1
}

for command in swift codesign security xcrun lipo gh; do
  command -v "$command" >/dev/null 2>&1 || { echo "Required command not found: $command" >&2; exit 1; }
done
[[ -x /usr/bin/ditto && -x /usr/sbin/spctl ]] || {
  echo "Required macOS packaging tools are unavailable." >&2
  exit 1
}

APP="$PROJECT_DIR/build/LazyStudio.app"
ZIP="$PROJECT_DIR/build/LazyStudio.zip"
NOTARY_ZIP="$PROJECT_DIR/build/LazyStudio-notarization.zip"

echo "Building universal2 Developer ID bundle…"
LAZYSTUDIO_SIGNING_MODE=release \
LAZYSTUDIO_BUILD_ARCHS=universal \
DEVELOPER_ID_APPLICATION="$IDENTITY" \
APP_VERSION="$VERSION" \
APP_BUILD_NUMBER="${APP_BUILD_NUMBER:-$VERSION}" \
  "$PROJECT_DIR/scripts/bundle.sh"

codesign --verify --deep --strict --verbose=2 "$APP"
rm -f "$ZIP" "$NOTARY_ZIP"

# Submit a fresh archive. After stapling, rebuild the public archive so the
# ticket shipped to users is the one verified below.
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$NOTARY_ZIP"
xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
/usr/sbin/spctl --assess --type execute --verbose=2 "$APP"

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
rm -f "$NOTARY_ZIP"

echo "Publishing v$VERSION…"
gh release create "v$VERSION" "$ZIP" \
  --title "LazyStudio $VERSION" \
  --notes "$NOTES" \
  --verify-tag

echo "Released v$VERSION — signed, notarized, stapled, and updater-ready."
