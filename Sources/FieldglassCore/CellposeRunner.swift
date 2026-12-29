import CoreGraphics
import Foundation

/// Standalone on-demand Cellpose segmentation runner for ANY image opened in Fieldglass
/// (`.ims`, OME-TIFF, BigTIFF, standard TIFF, PNG/JPG, `.npy`, `.nrrd`, OME-Zarr) — full image OR active ROI crop!
///
/// Automatically supports both **Cellpose v4 (`CellposeSAM` / `cpsam`)** and **Cellpose v3 (`cyto3`, `nuclei`, `cyto2`,
/// `tissuenet_cp3`, `livecell_cp3`, or local custom checkpoints)** with Apple Silicon MPS / CUDA GPU acceleration.
/// Writes a standard uint16 (or uint32 when > 65,534 cells) `*_mask.tif` aligned 1:1 with the full image
/// so Fieldglass attaches it immediately as a live GPU segmentation overlay.
public enum CellposeRunner {

    public struct ChannelInput: Sendable, Codable {
        public let wavelengthNm: Int?
        public let channelIndex: Int
        public let label: String
        public let filePath: String
        public let isMultichannelFile: Bool
        public let isIMS: Bool
        public let zIndex: Int?
        public let useMIP: Bool
        public let displayBlack: Double?
        public let displayWhite: Double?
        public let displayGamma: Double?
        public let tIndex: Int?

        public init(
            wavelengthNm: Int?,
            channelIndex: Int,
            label: String,
            filePath: String,
            isMultichannelFile: Bool,
            isIMS: Bool,
            zIndex: Int?,
            useMIP: Bool,
            displayBlack: Double? = nil,
            displayWhite: Double? = nil,
            displayGamma: Double? = nil,
            tIndex: Int? = nil
        ) {
            self.wavelengthNm = wavelengthNm
            self.channelIndex = channelIndex
            self.label = label
            self.filePath = filePath
            self.isMultichannelFile = isMultichannelFile
            self.isIMS = isIMS
            self.zIndex = zIndex
            self.useMIP = useMIP
            self.displayBlack = displayBlack
            self.displayWhite = displayWhite
            self.displayGamma = displayGamma
            self.tIndex = tIndex
        }
    }

    public struct CropRegion: Sendable, Codable, Equatable {
        public let x: Int
        public let y: Int
        public let width: Int
        public let height: Int

        public init(x: Int, y: Int, width: Int, height: Int) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public struct JobSpec: Sendable, Codable {
        public let outputMaskPath: String
        public let outputMetaPath: String
        public let imageWidth: Int
        public let imageHeight: Int
        public let channels: [ChannelInput]
        public let config: CellposeRunConfig
        public let crop: CropRegion?
        /// Optional list of specific ROI geometries (Rect, Oval, Polygon) for single-ROI or batch Multi-ROI segmentation!
        public let rois: [ROIScopeGeometry]
    }

    /// Finds a Python executable whose environment has `cellpose` installed (checks conda envs, venvs, Homebrew, PATH).
    public static func findPythonExecutable(overridePath: String? = nil) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        if let overridePath, !overridePath.trimmingCharacters(in: .whitespaces).isEmpty {
            let expanded = NSString(string: overridePath).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
        }

        var binDirs: [URL] = [
            home.appendingPathComponent(".fieldglass/env/bin"),
        ]
        for envKey in ["VIRTUAL_ENV", "CONDA_PREFIX"] {
            if let v = ProcessInfo.processInfo.environment[envKey], !v.isEmpty {
                binDirs.append(URL(fileURLWithPath: v).appendingPathComponent("bin"))
            }
        }
        binDirs += [
            home.appendingPathComponent("miniconda3/bin"),
            home.appendingPathComponent("miniforge3/bin"),
            home.appendingPathComponent("anaconda3/bin"),
            home.appendingPathComponent("mambaforge/bin"),
            home.appendingPathComponent("micromamba/bin"),
            URL(fileURLWithPath: "/opt/homebrew/bin"),
            URL(fileURLWithPath: "/usr/local/bin"),
        ]

        // Also scan named conda/mamba envs (e.g. miniconda3/envs/cellpose/bin, micromamba/envs/*/bin)
        for condaRoot in ["miniconda3/envs", "miniforge3/envs", "anaconda3/envs", "mambaforge/envs", "micromamba/envs"] {
            let envsDir = home.appendingPathComponent(condaRoot)
            if let children = try? fm.contentsOfDirectory(at: envsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                let sorted = children.sorted { a, b in
                    let aCP = a.lastPathComponent.localizedCaseInsensitiveContains("cellpose")
                    let bCP = b.lastPathComponent.localizedCaseInsensitiveContains("cellpose")
                    if aCP != bCP { return aCP }
                    return a.lastPathComponent < b.lastPathComponent
                }
                for env in sorted {
                    binDirs.append(env.appendingPathComponent("bin"))
                }
            }
        }

        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for entry in path.split(separator: ":") where !entry.isEmpty {
                binDirs.append(URL(fileURLWithPath: String(entry)))
            }
        }

        var seen = Set<String>()
        for dir in binDirs {
            let key = dir.standardizedFileURL.path
            guard seen.insert(key).inserted else { continue }
            let cli = dir.appendingPathComponent("cellpose")
            guard fm.isExecutableFile(atPath: cli.path) else { continue }
            for pyName in ["python3", "python"] {
                let py = dir.appendingPathComponent(pyName)
                if fm.isExecutableFile(atPath: py.path) {
                    return py
                }
            }
        }
        return nil
    }

    /// Picks the best nuclear/DAPI channel index in a bundle (405 nm / DAPI label, else channel 0).
    public static func defaultNuclearChannelIndex(in bundle: ChannelBundle?) -> Int {
        guard let b = bundle, !b.channels.isEmpty else { return 0 }
        if let idx = b.channels.firstIndex(where: {
            $0.wavelengthNm == 405 || $0.wavelengthNm == 385 || $0.wavelengthNm == 358
            || $0.label.localizedCaseInsensitiveContains("dapi")
            || $0.label.localizedCaseInsensitiveContains("hoechst")
            || $0.label.localizedCaseInsensitiveContains("nuc")
        }) {
            return idx
        }
        return 0
    }

    /// Picks a sensible membrane/cytoplasm channel index when available (first non-DAPI channel, else channel 0).
    public static func defaultCytoChannelIndex(in bundle: ChannelBundle?) -> Int {
        guard let b = bundle, !b.channels.isEmpty else { return 0 }
        let nuc = defaultNuclearChannelIndex(in: b)
        if let other = b.channels.indices.first(where: { $0 != nuc }) {
            return other
        }
        return 0
    }

    private static func sanitizedMaskTag(layerName: String, modelName: String) -> String {
        let modelComponent = URL(fileURLWithPath: modelName).lastPathComponent
        let modelFallback = FilenameSlugifier.slug(from: modelComponent, fallback: "cellpose")
        return FilenameSlugifier.slug(from: layerName, fallback: modelFallback)
    }

    private static func nextNonCollidingMaskURL(in outDir: URL, stem: String, tag: String) -> URL {
        let fm = FileManager.default
        let first = outDir.appendingPathComponent("\(stem)_fg_\(tag)_mask.tif")
        if !fm.fileExists(atPath: first.path) { return first }
        var n = 2
        while true {
            let candidate = outDir.appendingPathComponent("\(stem)_fg_\(tag)_\(n)_mask.tif")
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            n += 1
        }
    }

    /// Smart default `*_mask.tif` output path placed strictly in sibling `_fieldglass_masks/` with a
    /// `<stem>_fg_<tag>[_<n>]_mask.tif` filename so DIPS `_masks/<stem>_mask.tif` files are NEVER overwritten!
    public static func defaultOutputMaskURL(
        for bundle: ChannelBundle?,
        modelName: String = "cpsam",
        layerName: String = "",
        existingLayerCount: Int = 0
    ) -> URL {
        _ = existingLayerCount
        let tag = sanitizedMaskTag(layerName: layerName, modelName: modelName)
        guard let b = bundle else {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("_fieldglass_masks", isDirectory: true)
            return nextNonCollidingMaskURL(in: tmpDir, stem: "fieldglass", tag: tag)
        }
        let firstURL = b.sourceURLs.first ?? b.channels.first?.plane.url ?? b.sourceDirectory.appendingPathComponent("image.tif")
        let stem = DIPSInspector.tiffStem(of: firstURL)
        let outDir = b.sourceDirectory.appendingPathComponent("_fieldglass_masks", isDirectory: true)
        return nextNonCollidingMaskURL(in: outDir, stem: stem, tag: tag)
    }

    /// Hard non-overwrite guard: if `url` points at an existing DIPS `_masks/` file or any existing non-`_fg_`
    /// mask file, redirects cleanly into sibling `_fieldglass_masks/<stem>_fg_<tag>[_<n>]_mask.tif`.
    public static func protectExistingDIPSMask(
        url: URL,
        bundle: ChannelBundle? = nil,
        modelName: String = "cpsam",
        layerName: String = ""
    ) -> URL {
        let fm = FileManager.default
        let normPath = url.path.replacingOccurrences(of: "\\", with: "/")
        let exists = fm.fileExists(atPath: url.path)
        let isInDIPSMasksDir = normPath.contains("/_masks/")
        let isFieldglassNamed = url.lastPathComponent.contains("_fg_")
        guard exists && (isInDIPSMasksDir || !isFieldglassNamed) else {
            return url
        }
        if let bundle {
            return defaultOutputMaskURL(for: bundle, modelName: modelName, layerName: layerName)
        }
        let parent = url.deletingLastPathComponent()
        let rootDir = parent.lastPathComponent.lowercased() == "_masks" ? parent.deletingLastPathComponent() : parent
        let fgDir = rootDir.appendingPathComponent("_fieldglass_masks", isDirectory: true)
        var baseStem = url.deletingPathExtension().lastPathComponent
        for suf in ["_cp_masks", "_masks", "_mask"] {
            if baseStem.lowercased().hasSuffix(suf) {
                baseStem = String(baseStem.dropLast(suf.count))
                break
            }
        }
        if baseStem.isEmpty { baseStem = "image" }
        let tag = sanitizedMaskTag(layerName: layerName, modelName: modelName)
        return nextNonCollidingMaskURL(in: fgDir, stem: baseStem, tag: tag)
    }

    /// Builds a complete `JobSpec` from the active `ChannelBundle`, config, and single or multiple ROI geometries.
    public static func buildSpec(
        bundle: ChannelBundle,
        config: CellposeRunConfig,
        outputMaskURL: URL? = nil,
        activeROIRect: CGRect? = nil,
        roiGeometries: [ROIScopeGeometry] = [],
        currentZ: Int? = nil,
        useMIP: Bool = false,
        currentT: Int? = nil
    ) -> JobSpec {
        let uniqueFiles = Set(bundle.channels.map { $0.plane.url.standardizedFileURL.path })
        let isMultichannelFile = uniqueFiles.count == 1 && bundle.channels.count > 1

        let inputs: [ChannelInput] = bundle.channels.enumerated().map { idx, ch in
            let url = ch.plane.url
            return ChannelInput(
                wavelengthNm: ch.wavelengthNm,
                channelIndex: idx,
                label: ch.label,
                filePath: url.path,
                isMultichannelFile: isMultichannelFile,
                isIMS: url.pathExtension.lowercased() == "ims",
                zIndex: currentZ,
                useMIP: useMIP,
                displayBlack: Double(ch.display.blackPoint),
                displayWhite: Double(ch.display.whitePoint),
                displayGamma: Double(ch.display.gamma),
                tIndex: currentT
            )
        }

        let requestedOut = outputMaskURL ?? defaultOutputMaskURL(
            for: bundle, modelName: config.modelNameOrPath, layerName: config.layerName
        )
        let outMask = protectExistingDIPSMask(
            url: requestedOut,
            bundle: bundle,
            modelName: config.modelNameOrPath,
            layerName: config.layerName
        )
        let outMeta = outMask.deletingPathExtension().appendingPathExtension("cellpose.json")

        var resolvedROIs: [ROIScopeGeometry] = []
        if config.roiScope != .fullImage {
            if !roiGeometries.isEmpty {
                resolvedROIs = roiGeometries
            } else if config.roiScope == .activeRegion,
                      let r = activeROIRect,
                      let geom = ROIScopeGeometry.from(rect: r, name: "Active_ROI", imageWidth: bundle.width, imageHeight: bundle.height) {
                resolvedROIs = [geom]
            }
        }

        let crop: CropRegion? = resolvedROIs.count == 1
            ? CropRegion(x: resolvedROIs[0].x, y: resolvedROIs[0].y, width: resolvedROIs[0].width, height: resolvedROIs[0].height)
            : nil

        return JobSpec(
            outputMaskPath: outMask.path,
            outputMetaPath: outMeta.path,
            imageWidth: bundle.width,
            imageHeight: bundle.height,
            channels: inputs,
            config: config,
            crop: crop,
            rois: resolvedROIs
        )
    }

    /// Writes temporary driver script and JSON spec and returns `(scriptURL, specURL)`.
    public static func prepareExecutionFiles(spec: JobSpec) throws -> (scriptURL: URL, specURL: URL) {
        let tmp = FileManager.default.temporaryDirectory
        let tag = UUID().uuidString.prefix(8)
        let specURL = tmp.appendingPathComponent("fieldglass-cellpose-spec-\(tag).json")
        let scriptURL = tmp.appendingPathComponent("fieldglass-cellpose-run-\(tag).py")

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(spec).write(to: specURL, options: .atomic)
        try driverPythonScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        return (scriptURL, specURL)
    }

    public static func shellPreview(python: URL?, spec: JobSpec) -> String {
        let py = python?.path ?? "python3"
        let c = spec.config
        let chLabel = spec.channels.indices.contains(c.primaryChannelIndex)
            ? spec.channels[c.primaryChannelIndex].label
            : "Ch \(c.primaryChannelIndex + 1)"
        let diamStr = c.diameterPx > 0 ? String(format: "%.0fpx", c.diameterPx) : "auto"
        let scopeStr: String = {
            if spec.rois.count > 1 { return "\(spec.rois.count) ROIs" }
            if let r = spec.rois.first { return "\(r.name) (\(r.width)x\(r.height))" }
            if let c = spec.crop { return "ROI \(c.width)x\(c.height)@(\(c.x),\(c.y))" }
            return "full \(spec.imageWidth)x\(spec.imageHeight)"
        }()
        let scaleTag = c.intensityScaling == .linear ? "" : " · scale=\(c.intensityScaling.rawValue)"
        return "\(py) -u fieldglass_cellpose.py  # model=\(c.modelNameOrPath) · gpu=\(c.device) · ch=\(chLabel) · diam=\(diamStr)\(scaleTag) · \(scopeStr) -> \(URL(fileURLWithPath: spec.outputMaskPath).lastPathComponent)"
    }

    // MARK: - Self-Contained Cellpose v3 & v4 (CellposeSAM) Python Driver

    private static let driverPythonScript = #"""
import json, os, sys, time
import numpy as np

def _ims_sort_key(k):
    parts = k.split()
    try:
        return (0, int(parts[-1]), k)
    except Exception:
        return (1, 0, k)

def _read_ims_int(attrs, key):
    if attrs is None or key not in attrs:
        return None
    val = attrs[key]
    if isinstance(val, (int, np.integer)):
        return int(val)
    if isinstance(val, (bytes, bytearray, np.bytes_)):
        s = bytes(val).decode("utf-8", "ignore").strip("\x00 \t\r\n")
    elif isinstance(val, str):
        s = val.strip("\x00 \t\r\n")
    elif isinstance(val, np.ndarray):
        if val.dtype.kind == "S":
            s = val.tobytes().decode("utf-8", "ignore").strip("\x00 \t\r\n")
        elif val.dtype.kind == "U":
            s = "".join(val.ravel().tolist()).strip("\x00 \t\r\n")
        elif val.size == 1:
            return int(val.ravel()[0])
        else:
            return None
    else:
        s = str(val).strip("\x00 \t\r\n")
    try:
        return int(float(s)) if s else None
    except Exception:
        return None

def load_plane(ch):
    path = ch["filePath"]
    ext = os.path.splitext(path)[1].lower()
    if ch.get("isIMS") or ext == ".ims":
        import h5py
        with h5py.File(path, "r") as f:
            rl = f["DataSet"]["ResolutionLevel 0"]
            tp_keys = sorted(
                [k for k in rl.keys() if k.startswith("TimePoint ")],
                key=_ims_sort_key,
            ) or sorted(rl.keys())
            raw_t = ch.get("tIndex")
            t_idx = max(0, min(len(tp_keys) - 1, int(raw_t))) if raw_t is not None else 0
            tp = tp_keys[t_idx]
            ch_keys = sorted(
                [k for k in rl[tp].keys() if k.startswith("Channel ")],
                key=_ims_sort_key,
            ) or sorted(rl[tp].keys())
            c_idx = max(0, min(len(ch_keys) - 1, int(ch["channelIndex"])))
            ch_grp = rl[tp][ch_keys[c_idx]]
            ds = ch_grp["Data"]
            img_info = f["DataSetInfo"]["Image"].attrs if ("DataSetInfo" in f and "Image" in f["DataSetInfo"]) else None
            z_raw = _read_ims_int(ch_grp.attrs, "ImageSizeZ") or _read_ims_int(img_info, "Z")
            y_raw = _read_ims_int(ch_grp.attrs, "ImageSizeY") or _read_ims_int(img_info, "Y")
            x_raw = _read_ims_int(ch_grp.attrs, "ImageSizeX") or _read_ims_int(img_info, "X")
            if ds.ndim >= 3:
                z_len = min(z_raw, ds.shape[0]) if (z_raw is not None and z_raw > 0) else ds.shape[0]
                y_len = min(y_raw, ds.shape[1]) if (y_raw is not None and y_raw > 0) else ds.shape[1]
                x_len = min(x_raw, ds.shape[2]) if (x_raw is not None and x_raw > 0) else ds.shape[2]
                if ch.get("useMIP") or ch.get("zIndex") is None:
                    arr = np.max(ds[:z_len, :y_len, :x_len], axis=0)
                else:
                    zi = max(0, min(z_len - 1, int(ch["zIndex"])))
                    arr = ds[zi, :y_len, :x_len]
                return np.asarray(arr)[:y_len, :x_len]
            arr = np.squeeze(np.asarray(ds))
            y_len = min(y_raw, arr.shape[0]) if (y_raw is not None and y_raw > 0) else arr.shape[0]
            x_len = min(x_raw, arr.shape[1]) if (x_raw is not None and x_raw > 0) else arr.shape[1]
            return arr[:y_len, :x_len]
    if ext == ".npy":
        arr = np.squeeze(np.load(path))
        if arr.ndim == 2:
            return np.asarray(arr)
        c_idx = int(ch["channelIndex"])
        if arr.ndim == 3:
            if arr.shape[0] <= 12 and arr.shape[0] > c_idx:
                return np.asarray(arr[c_idx])
            if arr.shape[-1] <= 12 and arr.shape[-1] > c_idx:
                return np.asarray(arr[..., c_idx])
        return np.asarray(arr[max(0, min(arr.shape[0] - 1, c_idx))])
    axes = None
    try:
        import tifffile
        with tifffile.TiffFile(path) as tf:
            if tf.series:
                axes = str(tf.series[0].axes or "").upper() if hasattr(tf.series[0], "axes") else ""
                arr = tf.series[0].asarray()
            else:
                arr = tf.asarray()
    except Exception:
        from PIL import Image
        arr = np.asarray(Image.open(path))
    if axes and len(axes) == arr.ndim and "Y" in axes and "X" in axes:
        axes_list = list(axes)
        if "T" in axes_list:
            t_ax = axes_list.index("T")
            raw_t = ch.get("tIndex")
            ti = max(0, min(arr.shape[t_ax] - 1, int(raw_t))) if raw_t is not None else 0
            arr = np.take(arr, ti, axis=t_ax)
            axes_list.pop(t_ax)
        sliced_c = False
        if "C" in axes_list:
            c_ax = axes_list.index("C")
            ci = max(0, min(arr.shape[c_ax] - 1, int(ch["channelIndex"])))
            arr = np.take(arr, ci, axis=c_ax)
            axes_list.pop(c_ax)
            sliced_c = True
        if "S" in axes_list:
            s_ax = axes_list.index("S")
            si = 0 if sliced_c else max(0, min(arr.shape[s_ax] - 1, int(ch["channelIndex"])))
            arr = np.take(arr, si, axis=s_ax)
            axes_list.pop(s_ax)
            sliced_c = True
        if "Z" in axes_list:
            z_ax = axes_list.index("Z")
            if ch.get("useMIP") or ch.get("zIndex") is None:
                arr = np.max(arr, axis=z_ax)
            else:
                zi = max(0, min(arr.shape[z_ax] - 1, int(ch["zIndex"])))
                arr = np.take(arr, zi, axis=z_ax)
            axes_list.pop(z_ax)
        while len(axes_list) > 2:
            ax = next(i for i, a in enumerate(axes_list) if a not in ("Y", "X"))
            ax_name = axes_list.pop(ax)
            c_idx = int(ch["channelIndex"])
            if ax_name in ("I", "Q"):
                if ch.get("isMultichannelFile") and not sliced_c and arr.shape[ax] <= 12 and arr.shape[ax] > c_idx:
                    arr = np.take(arr, c_idx, axis=ax)
                    sliced_c = True
                elif ch.get("useMIP") or ch.get("zIndex") is None:
                    arr = np.max(arr, axis=ax)
                else:
                    zi = max(0, min(arr.shape[ax] - 1, int(ch["zIndex"])))
                    arr = np.take(arr, zi, axis=ax)
            else:
                arr = np.take(arr, 0, axis=ax)
        if axes_list == ["X", "Y"]:
            arr = np.swapaxes(arr, 0, 1)
        if arr.ndim == 2:
            return np.asarray(arr)
    arr = np.squeeze(arr)
    if arr.ndim == 2:
        return np.asarray(arr)
    if ch.get("isMultichannelFile"):
        c_idx = int(ch["channelIndex"])
        if arr.ndim == 3:
            if arr.shape[0] <= 12 and arr.shape[0] > c_idx:
                return np.asarray(arr[c_idx])
            if arr.shape[-1] <= 12 and arr.shape[-1] > c_idx:
                return np.asarray(arr[..., c_idx])
        elif arr.ndim == 4:
            if arr.shape[1] <= 12 and arr.shape[1] > c_idx:
                vol = arr[:, c_idx, :, :]
            else:
                vol = arr[max(0, min(c_idx, arr.shape[0] - 1))]
            if ch.get("useMIP") or ch.get("zIndex") is None:
                return np.max(vol, axis=0)
            return np.asarray(vol[max(0, min(vol.shape[0] - 1, int(ch["zIndex"])))])
    if arr.ndim == 3:
        if arr.shape[-1] in (3, 4) and int(ch["channelIndex"]) < arr.shape[-1]:
            return np.asarray(arr[..., int(ch["channelIndex"])])
        if ch.get("useMIP") or ch.get("zIndex") is None:
            return np.max(arr, axis=0)
        return np.asarray(arr[max(0, min(arr.shape[0] - 1, int(ch["zIndex"])))])
    raise ValueError(f"Unsupported array shape {arr.shape} for {path}")

def build_roi_interior_mask(roi, x0, y0, cw, ch_h):
    shape = roi.get("shape", "rect")
    if shape == "oval":
        yy, xx = np.ogrid[:ch_h, :cw]
        cx = (cw - 1) * 0.5
        cy = (ch_h - 1) * 0.5
        rx = max(1.0, cw * 0.5)
        ry = max(1.0, ch_h * 0.5)
        return ((xx - cx) / rx) ** 2 + ((yy - cy) / ry) ** 2 <= 1.0
    if shape == "polygon" and roi.get("polygon"):
        pts = np.asarray(roi["polygon"], dtype=np.float64)
        if len(pts) >= 3:
            lx = pts[:, 0] - x0
            ly = pts[:, 1] - y0
            yy, xx = np.mgrid[:ch_h, :cw]
            xx = xx + 0.5
            yy = yy + 0.5
            inside = np.zeros((ch_h, cw), dtype=bool)
            n = len(lx)
            j = n - 1
            for i in range(n):
                xi, yi = lx[i], ly[i]
                xj, yj = lx[j], ly[j]
                cond = ((yi > yy) != (yj > yy)) & (xx < (xj - xi) * (yy - yi) / ((yj - yi) + 1e-12) + xi)
                inside ^= cond
                j = i
            return inside
    return None

def select_best_device(torch, device_pref):
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    pref = (device_pref or "auto").lower()
    if pref == "cpu":
        return torch.device("cpu"), False
    mps_ok = hasattr(torch.backends, "mps") and torch.backends.mps.is_available() and torch.backends.mps.is_built()
    cuda_ok = torch.cuda.is_available()
    if pref == "mps":
        return (torch.device("mps"), True) if mps_ok else (torch.device("cpu"), False)
    if pref == "cuda":
        return (torch.device("cuda"), True) if cuda_ok else (torch.device("cpu"), False)
    if cuda_ok:
        return torch.device("cuda"), True
    if mps_ok:
        return torch.device("mps"), True
    return torch.device("cpu"), False

def main():
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    spec_path = sys.argv[1]
    with open(spec_path, "r", encoding="utf-8") as f:
        spec = json.load(f)

    cfg = spec["config"]
    channels = spec["channels"]
    out_mask_path = spec["outputMaskPath"]
    out_meta_path = spec["outputMetaPath"]
    os.makedirs(os.path.dirname(os.path.abspath(out_mask_path)), exist_ok=True)

    p_idx = max(0, min(len(channels) - 1, int(cfg.get("primaryChannelIndex", 0))))
    s_idx = cfg.get("secondaryChannelIndex")
    model_name = cfg.get("modelNameOrPath") or "cpsam"
    diam = float(cfg.get("diameterPx", 0.0))
    flow_thr = float(cfg.get("flowThreshold", 0.4))
    cp_thr = float(cfg.get("cellprobThreshold", 0.0))
    min_size = int(cfg.get("minSizePx", 15))
    device_pref = cfg.get("device", "auto")
    intensity_scaling = (cfg.get("intensityScaling") or "linear").lower()
    rois = spec.get("rois") or []
    crop = spec.get("crop")
    if not rois and crop:
        rois = [{"name": "Active_ROI", "shape": "rect", **crop}]

    t0 = time.time()
    print(f"[Fieldglass Cellpose] Loading primary channel: {channels[p_idx]['label']} (scaling={intensity_scaling})", flush=True)
    im1 = load_plane(channels[p_idx]).astype(np.float32)
    full_h, full_w = im1.shape[:2]

    im2 = None
    if s_idx is not None and 0 <= int(s_idx) < len(channels) and int(s_idx) != p_idx:
        print(f"[Fieldglass Cellpose] Loading secondary channel: {channels[int(s_idx)]['label']}", flush=True)
        im2 = load_plane(channels[int(s_idx)]).astype(np.float32)
        cp_channels = [1, 2]
    else:
        cp_channels = [0, 0]

    def scale_plane(arr, ch_info):
        if intensity_scaling == "log":
            nz = arr[arr > 0]
            if not nz.size:
                return np.zeros_like(arr, dtype=np.float32)
            # Only subtract a 1st-percentile camera pedestal when the image actually has a non-zero
            # background (>=50% positive pixels). On zero-background / background-subtracted images
            # with sparse bright objects, subtracting p1(nz) would erase constant positive signal!
            has_camera_bg = (nz.size * 2 >= arr.size)
            p1 = float(np.percentile(nz, 1)) if has_camera_bg else 0.0
            if has_camera_bg and float(np.max(nz)) <= p1 + 1e-6:
                p1 = 0.0
            lg = np.where(arr > 0, np.log1p(np.maximum(0.0, arr - p1)), 0.0).astype(np.float32)
            lg_nz = lg[arr > 0]
            if not lg_nz.size:
                return lg
            lo, hi = [float(v) for v in np.percentile(lg_nz, [5, 99.5])]
            if hi <= lo + 1e-6:
                hi = float(np.max(lg))
                lo = 0.0
            if hi <= lo + 1e-6:
                return np.zeros_like(lg, dtype=np.float32)
            return np.clip((lg - lo) / (hi - lo), 0.0, 1.0).astype(np.float32)
        if intensity_scaling == "display":
            bp = ch_info.get("displayBlack")
            wp = ch_info.get("displayWhite")
            gm = ch_info.get("displayGamma")
            if bp is not None and wp is not None and float(wp) > float(bp):
                norm = np.clip((arr - float(bp)) / (float(wp) - float(bp)), 0.0, 1.0)
                g = float(gm) if (gm is not None and float(gm) > 0.05) else 1.0
                if abs(g - 1.0) > 1e-3:
                    norm = np.power(norm, g)
                return norm.astype(np.float32)
        return arr

    import torch
    import cellpose
    from cellpose import models

    cp_ver = str(getattr(cellpose, "version", "4.0"))
    is_v4 = cp_ver.startswith("4")
    device_obj, use_gpu = select_best_device(torch, device_pref)
    print(f"[Fieldglass Cellpose] cellpose v{cp_ver} · device={device_obj} (MPS/GPU={use_gpu}) · model={model_name} · scaling={intensity_scaling} · scope={'full' if not rois else f'{len(rois)} ROI(s)'}", flush=True)

    t_model = time.time()
    def make_model(dev_obj, gpu_flag):
        if is_v4:
            builtin_v4 = set(getattr(models, "MODEL_NAMES", ["cpsam"]) or ["cpsam"])
            builtin_v4.add("cpsam")
            model_arg = model_name if (os.path.exists(model_name) or model_name in builtin_v4) else "cpsam"
            if model_arg != model_name:
                print(f"[Fieldglass Cellpose] Cellpose v4 detected: using CellposeSAM ('cpsam') instead of legacy '{model_name}'", flush=True)
            return models.CellposeModel(gpu=gpu_flag, pretrained_model=model_arg, device=dev_obj)
        else:
            if os.path.exists(model_name):
                return models.CellposeModel(gpu=gpu_flag, pretrained_model=model_name, device=dev_obj)
            mtype = "cyto3" if model_name == "cpsam" else model_name
            try:
                return models.CellposeModel(gpu=gpu_flag, model_type=mtype, device=dev_obj)
            except TypeError:
                return models.CellposeModel(gpu=gpu_flag, model_type=mtype)

    model = make_model(device_obj, use_gpu)
    print(f"[Fieldglass Cellpose] Model ready on {device_obj} in {time.time() - t_model:.2f}s", flush=True)

    eval_kwargs = dict(
        diameter=diam if diam > 0 else None,
        flow_threshold=flow_thr,
        cellprob_threshold=cp_thr,
        min_size=min_size,
    )
    if intensity_scaling in ("display", "log"):
        eval_kwargs["normalize"] = False
    if not is_v4:
        eval_kwargs["channels"] = cp_channels

    def run_eval_safe(arr):
        nonlocal model, device_obj, use_gpu
        try:
            res = model.eval(arr, **eval_kwargs)
        except RuntimeError as e:
            if use_gpu and device_obj.type == "mps":
                print(f"[Fieldglass Cellpose] MPS op unsupported ({e}); falling back cleanly to CPU…", flush=True)
                device_obj = torch.device("cpu")
                use_gpu = False
                model = make_model(device_obj, False)
                res = model.eval(arr, **eval_kwargs)
            else:
                raise
        masks_out = np.asarray(res[0])
        peak_cp = None
        try:
            flows = res[1]
            if flows is not None and len(flows) >= 3 and flows[2] is not None:
                peak_cp = float(np.nanmax(flows[2]))
        except Exception:
            pass
        return masks_out, peak_cp

    def print_zero_hint(raw_plane, peak_cp):
        p1, p50, p99, mx = [float(v) for v in np.percentile(raw_plane, [1, 50, 99, 100])]
        cp_str = f"peak cellprob={peak_cp:.2f} (thr={cp_thr:.2f})" if peak_cp is not None else f"thr={cp_thr:.2f}"
        skewed = (p99 - p50) > 6.0 * max(1.0, p50 - p1) and mx > p50 * 8.0
        if diam <= 0:
            print(
                f"[Fieldglass Cellpose]   Hint: 0 objects ({cp_str}; p1={p1:.0f}, p50={p50:.0f}, p99={p99:.0f}). "
                f"With Diam=auto, CellposeSAM runs at ~30 px cell scale; for small foci (6–15 px), "
                f"set Diam = 8 px, Flow = 0.80, Cellprob = -1.5, Scaling = Log (log1p) (Foci / Small preset), "
                f"or use Spots (⇧⌘O) / GPU Threshold (⇧⌘T).",
                flush=True,
            )
        elif intensity_scaling == "linear" and skewed:
            print(
                f"[Fieldglass Cellpose]   Hint: 0 objects ({cp_str}; skewed signal p50={p50:.0f}, p99={p99:.0f}, max={mx:.0f}). "
                f"Bright hotspots compress dimmer foci under Linear 1–99% scaling — try Scaling = Log (log1p), Display (B/W/γ), or the Foci / Small preset (or pick DAPI for nuclei).",
                flush=True,
            )
        else:
            print(
                f"[Fieldglass Cellpose]   Hint: 0 objects ({cp_str}; p1={p1:.0f}, p50={p50:.0f}, p99={p99:.0f}). "
                f"Check Primary Ch (e.g. DAPI for nuclei), try Log (log1p) / Display scaling, or lower Cellprob.",
                flush=True,
            )

    t_eval = time.time()
    roi_summaries = []
    if rois:
        full_mask_32 = np.zeros((full_h, full_w), dtype=np.uint32)
        next_id = 1
        # Give CellposeSAM real background context around tight single-cell / small ROIs so normalization
        # and boundary flows never collapse on a crop completely filled by one nucleus!
        pad_ctx = int(max(32, min(96, diam * 1.5 if diam > 0 else 48)))
        for r_i, roi in enumerate(rois, 1):
            r_name = roi.get("name") or f"ROI-{r_i}"
            x0 = max(0, min(full_w - 1, int(roi["x"])))
            y0 = max(0, min(full_h - 1, int(roi["y"])))
            cw = min(full_w - x0, max(1, int(roi["width"])))
            ch_h = min(full_h - y0, max(1, int(roi["height"])))
            if cw <= 0 or ch_h <= 0:
                continue
            px0 = max(0, x0 - pad_ctx)
            py0 = max(0, y0 - pad_ctx)
            px1 = min(full_w, x0 + cw + pad_ctx)
            py1 = min(full_h, y0 + ch_h + pad_ctx)
            raw_sub1 = im1[py0:py1, px0:px1]
            sub1 = scale_plane(raw_sub1, channels[p_idx])
            if im2 is not None:
                sub2 = scale_plane(im2[py0:py1, px0:px1], channels[int(s_idx)])
                sub_padded = np.stack([sub1, sub2], axis=-1)
            else:
                sub_padded = sub1
            print(f"[Fieldglass Cellpose] [{r_i}/{len(rois)}] Segmenting '{r_name}' ({cw}×{ch_h} + {pad_ctx}px context -> {px1-px0}×{py1-py0})…", flush=True)
            masks_padded, peak_cp = run_eval_safe(sub_padded)
            oy = y0 - py0
            ox = x0 - px0
            masks_sub = masks_padded[oy:oy+ch_h, ox:ox+cw].copy()
            sub_h, sub_w = masks_sub.shape[:2]
            if sub_h <= 0 or sub_w <= 0:
                continue
            interior = build_roi_interior_mask(roi, x0, y0, masks_sub.shape[1], masks_sub.shape[0])
            if interior is not None:
                masks_sub = np.where(interior, masks_sub, 0)
            uniq = np.unique(masks_sub)
            uniq = uniq[uniq > 0]
            if len(uniq) > 0:
                remap = np.zeros(int(uniq.max()) + 1, dtype=np.uint32)
                for u in uniq:
                    remap[int(u)] = next_id
                    next_id += 1
                relabeled = remap[masks_sub.astype(np.int64)]
                target = full_mask_32[y0:y0+sub_h, x0:x0+sub_w]
                full_mask_32[y0:y0+sub_h, x0:x0+sub_w] = np.where(relabeled > 0, relabeled, target)
            roi_summaries.append({"name": r_name, "shape": roi.get("shape", "rect"), "x": x0, "y": y0, "width": sub_w, "height": sub_h, "object_count": int(len(uniq))})
            print(f"[Fieldglass Cellpose]   '{r_name}': {len(uniq):,} objects", flush=True)
            if len(uniq) == 0:
                print_zero_hint(raw_sub1, peak_cp)
        max_id = int(full_mask_32.max())
        dtype = np.uint16 if max_id <= 65535 else np.uint32
        full_mask = full_mask_32.astype(dtype)
        n_cells = int(len(np.unique(full_mask)) - (1 if 0 in full_mask else 0))
    else:
        scaled1 = scale_plane(im1, channels[p_idx])
        if im2 is not None:
            scaled2 = scale_plane(im2, channels[int(s_idx)])
            img = np.stack([scaled1, scaled2], axis=-1)
        else:
            img = scaled1
        print(f"[Fieldglass Cellpose] Running full-image inference on {img.shape}…", flush=True)
        masks_full, peak_cp = run_eval_safe(img)
        max_id = int(masks_full.max()) if masks_full.size else 0
        dtype = np.uint16 if max_id <= 65535 else np.uint32
        full_mask = masks_full.astype(dtype)
        n_cells = int(len(np.unique(full_mask)) - (1 if 0 in full_mask else 0))
        if n_cells == 0:
            print_zero_hint(im1, peak_cp)
    dt_eval = time.time() - t_eval

    # Hard safety guard: NEVER overwrite an existing DIPS _masks/ file or non-_fg_ mask file!
    norm_out = out_mask_path.replace("\\", "/")
    if os.path.exists(out_mask_path) and ("/_masks/" in norm_out or "_fg_" not in os.path.basename(out_mask_path)):
        parent_dir = os.path.dirname(os.path.abspath(out_mask_path))
        if os.path.basename(parent_dir).lower() == "_masks":
            fg_dir = os.path.join(os.path.dirname(parent_dir), "_fieldglass_masks")
        else:
            fg_dir = os.path.join(parent_dir, "_fieldglass_masks")
        os.makedirs(fg_dir, exist_ok=True)
        base_stem = os.path.splitext(os.path.basename(out_mask_path))[0]
        for suf in ("_cp_masks", "_masks", "_mask"):
            if base_stem.lower().endswith(suf):
                base_stem = base_stem[:-len(suf)]
                break
        if not base_stem:
            base_stem = "image"
        raw_tag = (cfg.get("layerName") or os.path.basename(model_name) or "cellpose").strip()
        tag_slug = "".join(c if (c.isalnum() or c in "._-") else "_" for c in raw_tag).strip("._-") or "cellpose"
        n = 1
        while True:
            cand_name = f"{base_stem}_fg_{tag_slug}_mask.tif" if n == 1 else f"{base_stem}_fg_{tag_slug}_{n}_mask.tif"
            cand_path = os.path.join(fg_dir, cand_name)
            if not os.path.exists(cand_path):
                out_mask_path = cand_path
                out_meta_path = os.path.splitext(cand_path)[0] + ".cellpose.json"
                break
            n += 1
        print(f"[Fieldglass Cellpose] Protected existing DIPS mask — writing new layer to {out_mask_path}", flush=True)

    os.makedirs(os.path.dirname(os.path.abspath(out_mask_path)), exist_ok=True)
    import tifffile
    tifffile.imwrite(out_mask_path, full_mask, compression="zlib")

    elapsed = time.time() - t0
    meta = {
        "tool": "cellpose",
        "cellpose_version": cp_ver,
        "model": model_name,
        "layer_name": cfg.get("layerName") or model_name,
        "device": str(device_obj),
        "primary_channel": channels[p_idx]["label"],
        "diameter_px": diam,
        "flow_threshold": flow_thr,
        "cellprob_threshold": cp_thr,
        "min_size_px": min_size,
        "rois": roi_summaries,
        "cell_count": n_cells,
        "mask_path": out_mask_path,
        "eval_sec": round(dt_eval, 3),
        "total_sec": round(elapsed, 3),
    }
    with open(out_meta_path, "w", encoding="utf-8") as mf:
        json.dump(meta, mf, indent=2)

    print(f"[Fieldglass Cellpose] Done in {elapsed:.2f}s ({device_obj}) — {n_cells:,} objects -> {out_mask_path}", flush=True)

if __name__ == "__main__":
    main()
"""#
}
