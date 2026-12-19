#!/bin/bash
# Build a distributable drag-to-Applications Fieldglass DMG from build/Fieldglass.app.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

VERSION="${1:-1.0.0}"
APP="${ROOT}/build/Fieldglass.app"
ARCH="$(uname -m)"
DMG="${ROOT}/build/Fieldglass-v${VERSION}-${ARCH}.dmg"

if [[ ! -d "${APP}" ]]; then
  echo "==> ${APP} not found; building first"
  "${ROOT}/scripts/build-app.sh"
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
