#!/bin/bash
# Build a distributable drag-to-Applications Fieldglass DMG from build/Fieldglass.app.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

DEFAULT_VERSION="$(sed -n 's/^APP_VERSION="\${FIELDGLASS_VERSION:-\([^}]*\)}"$/\1/p' "${ROOT}/scripts/build-app.sh" | head -n 1)"
VERSION="${1:-${FIELDGLASS_VERSION:-${DEFAULT_VERSION:-1.4.0}}}"
APP="${ROOT}/build/Fieldglass.app"
ARCH="$(uname -m)"
DMG="${ROOT}/build/Fieldglass-v${VERSION}-${ARCH}.dmg"

INSTALLED_VERSION=""
if [[ -f "${APP}/Contents/Info.plist" ]]; then
  INSTALLED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP}/Contents/Info.plist" 2>/dev/null || true)"
fi

if [[ ! -d "${APP}" || "${INSTALLED_VERSION}" != "${VERSION}" ]]; then
  echo "==> Building Fieldglass.app (v${VERSION})"
  FIELDGLASS_VERSION="${VERSION}" "${ROOT}/scripts/build-app.sh"
fi

codesign --verify --deep --strict "${APP}"

STAGE="$(mktemp -d "${ROOT}/build/.dmg-stage.XXXXXXXX")"
trap 'rm -rf "${STAGE}"' EXIT

ditto "${APP}" "${STAGE}/Fieldglass.app"
ln -s /Applications "${STAGE}/Applications"

rm -f "${DMG}"
echo "==> Creating ${DMG}"
hdiutil create \
  -volname "Fieldglass ${VERSION}" \
  -srcfolder "${STAGE}" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "${DMG}"

shasum -a 256 "${DMG}" | tee "${DMG}.sha256"
echo "DMG ready at ${DMG}"
