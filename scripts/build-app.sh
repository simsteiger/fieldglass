#!/bin/bash
# Build Fieldglass.app from this repo. Safe to run from any working directory.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

require() {
  command -v "$1" >/dev/null 2>&1 || { echo "error: required tool not found: $1" >&2; exit 1; }
}
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--install" ) ]]; then
  echo "Usage: $0 [--install]" >&2
  exit 2
fi
require swift
require swiftc
require iconutil
require codesign
require otool
require lipo
APP_VERSION="${FIELDGLASS_VERSION:-1.4.0}"
BUILD_VERSION="$(date +%Y%m%d%H%M%S)"
has_relocatable_hdf5() {
  local dir="$1"
  [[ -d "${dir}" ]] || return 1
  local h5 z
  h5="$(find "${dir}" -maxdepth 1 -type f -name 'libhdf5.[0-9]*.dylib' ! -name '*_hl*' 2>/dev/null | LC_ALL=C sort | tail -n 1)"
  z="$(find "${dir}" -maxdepth 1 -type f -name 'libz.*.dylib' 2>/dev/null | LC_ALL=C sort | tail -n 1)"
  [[ -n "${h5}" && -n "${z}" ]]
}

resolve_hdf5_dir() {
  if [[ -n "${FIELDGLASS_HDF5_DIR:-}" ]] && has_relocatable_hdf5 "${FIELDGLASS_HDF5_DIR}"; then
    echo "${FIELDGLASS_HDF5_DIR}"
    return 0
  fi
  local candidates=(
    "${HOME}/.fieldglass/env/lib/python3.12/site-packages/h5py/.dylibs"
    "${HOME}/.fieldglass/env/lib/python3.11/site-packages/h5py/.dylibs"
    "${HOME}/.fieldglass/env/lib/python3.13/site-packages/h5py/.dylibs"
    "/Applications/Fieldglass.app/Contents/Frameworks"
  )
  local c
  for c in "${candidates[@]}"; do
    if has_relocatable_hdf5 "${c}"; then
      echo "${c}"
      return 0
    fi
  done
  local pybin pydir
  for pybin in "${HOME}/.fieldglass/env/bin/python" python3; do
    if [[ -x "${pybin}" ]] || command -v "${pybin}" >/dev/null 2>&1; then
      pydir="$("${pybin}" -c 'import h5py, os; print(os.path.join(os.path.dirname(h5py.__file__), ".dylibs"))' 2>/dev/null || true)"
      if [[ -n "${pydir}" ]] && has_relocatable_hdf5 "${pydir}"; then
        echo "${pydir}"
        return 0
      fi
    fi
  done
  return 1
}
DYLIBS="$(resolve_hdf5_dir || true)"
if [[ -z "${DYLIBS}" ]]; then
  cat >&2 <<'HINT'
error: could not locate bundled arm64 HDF5 dylibs (libhdf5.*.dylib and libz.*.dylib).
Install h5py or set FIELDGLASS_HDF5_DIR before running build-app.sh, for example:
  python3 -m venv /tmp/fg-h5 && /tmp/fg-h5/bin/pip install --only-binary=:all: h5py
  FIELDGLASS_HDF5_DIR="$(/tmp/fg-h5/bin/python -c 'import h5py, os; print(os.path.join(os.path.dirname(h5py.__file__), ".dylibs"))')" ./scripts/build-app.sh
HINT
  exit 1
fi
HDF5_LIB_NAME="$(basename "$(find "${DYLIBS}" -maxdepth 1 -type f -name 'libhdf5.[0-9]*.dylib' ! -name '*_hl*' | LC_ALL=C sort | tail -n 1)")"
ZLIB_LIB_NAME="$(basename "$(find "${DYLIBS}" -maxdepth 1 -type f -name 'libz.*.dylib' | LC_ALL=C sort | tail -n 1)")"
LIBRARIES=("${ZLIB_LIB_NAME}" "${HDF5_LIB_NAME}")

echo "==> swift build -c release"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

if [[ -x "${BIN_DIR}/Fieldglass" ]]; then
  SRC_BIN="${BIN_DIR}/Fieldglass"
elif [[ -x "${BIN_DIR}/FieldglassApp" ]]; then
  SRC_BIN="${BIN_DIR}/FieldglassApp"
else
  echo "error: release executable not found in ${BIN_DIR}" >&2
  exit 1
fi

echo "==> icon"
ICONSET="${ROOT}/build/Fieldglass.iconset"
mkdir -p "${ROOT}/build"
swift "${ROOT}/scripts/generate-icon.swift" "${ICONSET}"
iconutil -c icns "${ICONSET}" -o "${ROOT}/build/Fieldglass.icns"

APP="${ROOT}/build/Fieldglass.app"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "${SRC_BIN}" "${APP}/Contents/MacOS/Fieldglass"
chmod +x "${APP}/Contents/MacOS/Fieldglass"
cp "${ROOT}/build/Fieldglass.icns" "${APP}/Contents/Resources/Fieldglass.icns"

FRAMEWORKS="${APP}/Contents/Frameworks"
mkdir -p "${FRAMEWORKS}"
for lib in "${LIBRARIES[@]}"; do
  src="${DYLIBS}/${lib}"
  if [[ ! -f "${src}" || "$(lipo -archs "${src}")" != arm64 ]]; then
    echo "error: expected pinned arm64 dylib at ${src}" >&2
    exit 1
  fi
  cp "${src}" "${FRAMEWORKS}/${lib}"
done
# The first load command is the library's own install name, not a dependency.
dependencies() {
  otool -L "$1" | awk 'NR > 2 { print $1 }'
}
if [[ "$(dependencies "${FRAMEWORKS}/${HDF5_LIB_NAME}" | LC_ALL=C sort)" != $'/usr/lib/libSystem.B.dylib\n@loader_path/'"${ZLIB_LIB_NAME}" ||
      "$(dependencies "${FRAMEWORKS}/${ZLIB_LIB_NAME}")" != /usr/lib/libSystem.B.dylib ]]; then
  echo "error: unexpected HDF5/zlib dependencies. Only bundled zlib and libSystem are allowed." >&2
  otool -L "${FRAMEWORKS}/"*.dylib >&2
  exit 1
fi
for lib in "${LIBRARIES[@]}"; do
  codesign --force --sign - "${FRAMEWORKS}/${lib}"
done

cat > "${APP}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Fieldglass</string>
	<key>CFBundleURLTypes</key>
	<array>
		<dict>
			<key>CFBundleURLName</key>
			<string>de.simonsteiger.fieldglass.url</string>
			<key>CFBundleURLSchemes</key>
			<array><string>fieldglass</string></array>
		</dict>
	</array>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.graphics-design</string>
	<key>NSAppleEventsUsageDescription</key>
	<string>Fieldglass reads the current Finder selection when you trigger QuickView from the menu bar or hotkey.</string>
	<key>NSServices</key>
	<array>
		<dict>
			<key>NSMenuItem</key><dict><key>default</key><string>QuickView in Fieldglass</string></dict>
			<key>NSMessage</key><string>quickViewService</string>
			<key>NSPortName</key><string>Fieldglass</string>
			<key>NSSendFileTypes</key>
			<array>
				<string>public.image</string>
				<string>public.tiff</string>
				<string>com.bitplane.imaris</string>
				<string>org.openmicroscopy.ome-zarr</string>
				<string>de.simonsteiger.fieldglass.spatial</string>
				<string>de.simonsteiger.fieldglass.project</string>
				<string>public.data</string>
				<string>public.folder</string>
			</array>
			<key>NSRequiredContext</key><dict/>
		</dict>
		<dict>
			<key>NSMenuItem</key><dict><key>default</key><string>Open in Fiji (via Fieldglass)</string></dict>
			<key>NSMessage</key><string>openInFijiService</string>
			<key>NSPortName</key><string>Fieldglass</string>
			<key>NSSendFileTypes</key>
			<array>
				<string>public.image</string>
				<string>public.tiff</string>
				<string>com.bitplane.imaris</string>
				<string>org.openmicroscopy.ome-zarr</string>
				<string>public.data</string>
				<string>public.folder</string>
			</array>
			<key>NSRequiredContext</key><dict/>
		</dict>
	</array>
	<key>UTImportedTypeDeclarations</key>
	<array>
		<dict>
			<key>UTTypeIdentifier</key><string>com.bitplane.imaris</string>
			<key>UTTypeDescription</key><string>Imaris image</string>
			<key>UTTypeConformsTo</key><array><string>public.data</string></array>
			<key>UTTypeTagSpecification</key>
			<dict><key>public.filename-extension</key><array><string>ims</string></array></dict>
		</dict>
		<dict>
			<key>UTTypeIdentifier</key><string>de.simonsteiger.fieldglass.spatial</string>
			<key>UTTypeDescription</key><string>Fieldglass Spatial Companion Bundle</string>
			<key>UTTypeConformsTo</key><array><string>com.apple.package</string><string>public.directory</string></array>
			<key>UTTypeTagSpecification</key>
			<dict><key>public.filename-extension</key><array><string>fgspatial</string></array></dict>
		</dict>
		<dict>
			<key>UTTypeIdentifier</key><string>de.simonsteiger.fieldglass.project</string>
			<key>UTTypeDescription</key><string>Fieldglass Multimodal Workspace</string>
			<key>UTTypeConformsTo</key><array><string>com.apple.package</string><string>public.directory</string></array>
			<key>UTTypeTagSpecification</key>
			<dict><key>public.filename-extension</key><array><string>fgproject</string></array></dict>
		</dict>
		<dict>
			<key>UTTypeIdentifier</key><string>org.openmicroscopy.ome-zarr</string>
			<key>UTTypeDescription</key><string>OME-Zarr Multiscale Store</string>
			<key>UTTypeConformsTo</key><array><string>public.directory</string></array>
			<key>UTTypeTagSpecification</key>
			<dict><key>public.filename-extension</key><array><string>zarr</string></array></dict>
		</dict>
	</array>
	<key>CFBundleDocumentTypes</key>
	<array>
		<dict>
			<key>CFBundleTypeExtensions</key><array><string>ims</string></array>
			<key>CFBundleTypeName</key><string>Imaris image</string>
			<key>CFBundleTypeRole</key><string>Viewer</string>
			<key>LSHandlerRank</key><string>Alternate</string>
			<key>LSItemContentTypes</key><array><string>com.bitplane.imaris</string></array>
		</dict>
		<dict>
			<key>CFBundleTypeExtensions</key>
			<array>
				<string>tif</string>
				<string>tiff</string>
				<string>btf</string>
				<string>tf8</string>
				<string>qptiff</string>
				<string>svs</string>
			</array>
			<key>CFBundleTypeName</key>
			<string>TIFF / OME-TIFF / BigTIFF image</string>
			<key>CFBundleTypeRole</key>
			<string>Viewer</string>
			<key>LSHandlerRank</key>
			<string>Alternate</string>
			<key>LSItemContentTypes</key>
			<array>
				<string>public.tiff</string>
			</array>
		</dict>
		<dict>
			<key>CFBundleTypeExtensions</key>
			<array>
				<string>png</string>
				<string>jpg</string>
				<string>jpeg</string>
				<string>webp</string>
				<string>heic</string>
				<string>heif</string>
				<string>bmp</string>
				<string>jp2</string>
			</array>
			<key>CFBundleTypeName</key>
			<string>Standard Image</string>
			<key>CFBundleTypeRole</key>
			<string>Viewer</string>
			<key>LSHandlerRank</key>
			<string>Alternate</string>
			<key>LSItemContentTypes</key>
			<array>
				<string>public.png</string>
				<string>public.jpeg</string>
				<string>org.webmproject.webp</string>
				<string>public.heic</string>
				<string>public.heif</string>
				<string>com.microsoft.bmp</string>
				<string>public.jpeg-2000</string>
			</array>
		</dict>
		<dict>
			<key>CFBundleTypeExtensions</key>
			<array>
				<string>npy</string>
				<string>nrrd</string>
				<string>czi</string>
				<string>nd2</string>
				<string>lif</string>
				<string>lsm</string>
				<string>oib</string>
				<string>oif</string>
				<string>vsi</string>
				<string>roi</string>
				<string>lut</string>
			</array>
			<key>CFBundleTypeName</key>
			<string>Scientific Microscopy / Fiji Sidecar</string>
			<key>CFBundleTypeRole</key>
			<string>Viewer</string>
			<key>LSHandlerRank</key>
			<string>Alternate</string>
		</dict>
		<dict>
			<key>CFBundleTypeExtensions</key><array><string>fgspatial</string></array>
			<key>CFBundleTypeName</key><string>Fieldglass Spatial Companion Bundle</string>
			<key>CFBundleTypeRole</key><string>Viewer</string>
			<key>LSHandlerRank</key><string>Owner</string>
			<key>LSItemContentTypes</key><array><string>de.simonsteiger.fieldglass.spatial</string></array>
		</dict>
		<dict>
			<key>CFBundleTypeExtensions</key><array><string>fgproject</string></array>
			<key>CFBundleTypeName</key><string>Fieldglass Multimodal Workspace</string>
			<key>CFBundleTypeRole</key><string>Editor</string>
			<key>LSHandlerRank</key><string>Owner</string>
			<key>LSItemContentTypes</key><array><string>de.simonsteiger.fieldglass.project</string></array>
		</dict>
		<dict>
			<key>CFBundleTypeExtensions</key><array><string>zarr</string></array>
			<key>CFBundleTypeName</key><string>OME-Zarr Multiscale Store</string>
			<key>CFBundleTypeRole</key><string>Viewer</string>
			<key>LSHandlerRank</key><string>Alternate</string>
			<key>LSItemContentTypes</key><array><string>org.openmicroscopy.ome-zarr</string></array>
		</dict>
		<dict>
			<key>CFBundleTypeName</key>
			<string>Folder</string>
			<key>CFBundleTypeRole</key>
			<string>Viewer</string>
			<key>LSHandlerRank</key>
			<string>Alternate</string>
			<key>LSItemContentTypes</key>
			<array>
				<string>public.folder</string>
			</array>
		</dict>
	</array>
	<key>CFBundleExecutable</key>
	<string>Fieldglass</string>
	<key>CFBundleIconFile</key>
	<string>Fieldglass</string>
	<key>CFBundleIdentifier</key>
	<string>de.simonsteiger.fieldglass</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Fieldglass</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${APP_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD_VERSION}</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
EOF

ENTITLEMENTS="${ROOT}/build/QuickLook.entitlements"
cat > "${ENTITLEMENTS}" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.files.user-selected.read-only</key><true/>
</dict></plist>
EOF

build_extension() {
  local name="$1" suffix="$2" point="$3" principal="$4" attribute="$5"
  local bundle="${APP}/Contents/PlugIns/${name}.appex"
  mkdir -p "${bundle}/Contents/MacOS"
  echo "==> ${name}"
  swiftc -O -swift-version 6 -target "$(uname -m)-apple-macosx14.0" \
    -parse-as-library -application-extension -emit-executable -module-name "${name}" \
    -I "${BIN_DIR}" -I "${BIN_DIR}/Modules" -L "${BIN_DIR}" -lFieldglassCore \
    -Xlinker -e -Xlinker _NSExtensionMain \
    "${ROOT}/Sources/${name}/"*.swift -o "${bundle}/Contents/MacOS/${name}"
  cat > "${bundle}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>Fieldglass</string>
  <key>CFBundleName</key><string>${name}</string>
  <key>CFBundleExecutable</key><string>${name}</string>
  <key>CFBundleIdentifier</key><string>de.simonsteiger.fieldglass.${suffix}</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSExtension</key><dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.quicklook.${point}</string>
    <key>NSExtensionPrincipalClass</key><string>${principal}</string>
    <key>NSExtensionAttributes</key><dict>
      <key>QLFileExtensions</key><array><string>tif</string><string>tiff</string><string>ims</string></array>
      <key>QLSupportedContentTypes</key><array><string>public.tiff</string><string>com.bitplane.imaris</string></array>
      ${attribute}
    </dict>
  </dict>
</dict></plist>
EOF
  plutil -lint "${bundle}/Contents/Info.plist"
  codesign --force --sign - --entitlements "${ENTITLEMENTS}" "${bundle}"
}

verify_app() {
  local bundle signed lib
  codesign --verify --deep --strict "$1" || return 1
  for lib in "${LIBRARIES[@]}"; do
    [[ -f "$1/Contents/Frameworks/${lib}" ]] || { echo "error: missing ${lib}" >&2; return 1; }
    codesign --verify --strict "$1/Contents/Frameworks/${lib}" || return 1
  done
  for bundle in "$1"/Contents/PlugIns/*.appex; do
    signed="${ROOT}/build/$(basename "${bundle}").entitlements"
    codesign -d --entitlements - --xml "${bundle}" > "${signed}" || return 1
    for key in com.apple.security.app-sandbox com.apple.security.files.user-selected.read-only; do
      if [[ "$(/usr/libexec/PlistBuddy -c "Print :${key}" "${signed}")" != true ]]; then
        echo "error: missing ${key} on ${bundle}" >&2
        return 1
      fi
    done
  done
}

plutil -lint "${APP}/Contents/Info.plist"
build_extension FieldglassQuickLook quicklook preview FieldglassPreviewProvider \
  '<key>QLIsDataBasedPreview</key><true/>'
build_extension FieldglassThumbnail thumbnail thumbnail FieldglassThumbnailProvider \
  '<key>QLThumbnailMinimumDimension</key><integer>0</integer>'

# Nested code has its own sandbox entitlements. Only verify recursively.
codesign --force --sign - "${APP}"
verify_app "${APP}"
echo "Fieldglass.app ready at ${APP}"

# Recheck both the executable and full arguments before every signal, including
# escalation. Never target command-line exports, active MCP stdio servers, or similarly named processes.
gui_pid() {
  local executable args
  executable="$(ps -ww -p "$1" -o comm= 2>/dev/null)" || return 1
  [[ "${executable}" == "${DEST}/Contents/MacOS/Fieldglass" ||
     "${executable}" == "${APP}/Contents/MacOS/Fieldglass" ]] || return 1
  args="$(ps -ww -p "$1" -o command= 2>/dev/null)" || return 1
  [[ "${args}" != *--export* && "${args}" != *--mcp* ]]
}

stop_gui() {
  local pid executable args tick alive headless=0
  local -a pids=()
  while read -r pid executable; do
    [[ "${executable}" == "${DEST}/Contents/MacOS/Fieldglass" ||
       "${executable}" == "${APP}/Contents/MacOS/Fieldglass" ]] || continue
    args="$(ps -ww -p "${pid}" -o command= 2>/dev/null)" || continue
    if [[ "${args}" == *--export* || "${args}" == *--mcp* ]]; then
      headless=1
    else
      pids+=("${pid}")
    fi
  done < <(ps -axww -o pid=,comm=)
  (( ${#pids[@]} > 0 )) || return 0
  # Bundle-ID Apple events cannot distinguish a headless exporter/MCP server from a GUI process.
  if (( headless == 0 )); then
    osascript -e 'with timeout of 2 seconds' -e 'tell application id "de.simonsteiger.fieldglass" to quit' -e 'end timeout' || true
  fi
  for pid in "${pids[@]}"; do
    if gui_pid "${pid}"; then kill -TERM "${pid}" 2>/dev/null || true; fi
  done
  for ((tick=0; tick<50; tick++)); do
    alive=0
    for pid in "${pids[@]}"; do
      if gui_pid "${pid}"; then alive=1; break; fi
    done
    (( alive )) || return 0
    sleep 0.1
  done
  for pid in "${pids[@]}"; do
    if gui_pid "${pid}"; then kill -KILL "${pid}" 2>/dev/null || true; fi
  done
  sleep 1
  for pid in "${pids[@]}"; do
    if gui_pid "${pid}"; then echo "error: Fieldglass PID ${pid} did not exit" >&2; return 1; fi
  done
}

# On the same APFS volume, exchange two nonempty bundles in one atomic operation.
swap_apps() {
  swift -e 'import Darwin
    let args = CommandLine.arguments
    if renamex_np(args[1], args[2], UInt32(RENAME_SWAP)) != 0 { perror("renamex_np"); exit(1) }' "$1" "$2"
}

if [[ "${1:-}" == "--install" ]]; then
  DEST=/Applications/Fieldglass.app
  STAGE="$(mktemp -d /Applications/.Fieldglass.XXXXXXXX)"
  ditto "${APP}" "${STAGE}/Fieldglass.app"
  verify_app "${STAGE}/Fieldglass.app"
  stop_gui
  if [[ -e "${DEST}" ]]; then
    # A failed exchange leaves DEST untouched. Keep the old bundle until re-verification.
    swap_apps "${STAGE}/Fieldglass.app" "${DEST}"
    if ! verify_app "${DEST}"; then
      swap_apps "${STAGE}/Fieldglass.app" "${DEST}"
      echo "error: installed signature check failed, restored previous bundle" >&2
      exit 1
    fi
  else
    # No previous installation to roll back. A failed same-volume rename leaves the stage intact.
    mv "${STAGE}/Fieldglass.app" "${DEST}" || exit 1
    if ! verify_app "${DEST}"; then
      mv "${DEST}" "${STAGE}/Fieldglass.app"
      exit 1
    fi
  fi
  rm -rf "${STAGE}"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "${DEST}"
  for extension in "${DEST}"/Contents/PlugIns/*.appex; do
    identifier="$(plutil -extract CFBundleIdentifier raw "${extension}/Contents/Info.plist")"
    pluginkit -a "${extension}" || echo "warning: PlugInKit could not register ${identifier}" >&2
    pluginkit -e use -i "${identifier}" || echo "warning: PlugInKit could not enable ${identifier}" >&2
  done
  /System/Library/CoreServices/pbs -update 2>/dev/null || true
  qlmanage -r && qlmanage -r cache
  echo "Installed ${DEST}"
fi
