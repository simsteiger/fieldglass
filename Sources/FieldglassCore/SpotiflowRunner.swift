import Foundation

/// Smart single- and multi-configuration Spotiflow batch execution engine integrated with DIPS.
/// Runs one or more Spotiflow models (e.g., `general`, `hybiss`, `synth_complex`, or local custom checkpoints)
/// across selected fluorescence channels (skipping 405 nm DAPI by default), writes `dips spots`-compatible
/// CSVs + uint16 probability heatmaps into `_spots/<run_slug>/`, and streams progress live to Fieldglass.
public enum SpotiflowRunner {

    public struct ChannelInput: Sendable, Codable {
        public let wavelengthNm: Int?
        public let channelIndex: Int
        public let label: String
        public let filePath: String
        public let isMultichannelFile: Bool
        public let isIMS: Bool
        public let zIndex: Int?
        public let useMIP: Bool
    }

    public struct BatchSpec: Sendable, Codable {
        public let outputSpotsDir: String
        public let imageStem: String
        public let channels: [ChannelInput]
        public let runs: [SpotiflowRunConfig]
        public let multiRunSubfolders: Bool
        /// Optional ROI geometries to restrict Spotiflow detection (offsets spots back to full-image pixel space!).
        public let rois: [ROIScopeGeometry]
    }

    /// Finds a Python executable whose environment has `spotiflow` (`spotiflow-predict` sibling) installed.
    public static func findPythonExecutable(overridePath: String? = nil) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        if let overridePath, !overridePath.trimmingCharacters(in: .whitespaces).isEmpty {
            let expanded = NSString(string: overridePath).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
        }

        // Prioritize the unified ~/.fieldglass/env suite, active envs, and conda/mamba environments with spotiflow-predict
        var binDirs: [URL] = [
            home.appendingPathComponent(".fieldglass/env/bin"),
        ]
        for envKey in ["VIRTUAL_ENV", "CONDA_PREFIX"] {
            if let v = ProcessInfo.processInfo.environment[envKey], !v.isEmpty {
                binDirs.append(URL(fileURLWithPath: v).appendingPathComponent("bin"))
            }
        }
        binDirs += [
            home.appendingPathComponent("miniconda3/envs/spotiflow/bin"),
            home.appendingPathComponent("miniforge3/envs/spotiflow/bin"),
            home.appendingPathComponent("micromamba/envs/spotiflow/bin"),
            home.appendingPathComponent("miniconda3/bin"),
            home.appendingPathComponent("miniforge3/bin"),
            home.appendingPathComponent("micromamba/bin"),
            URL(fileURLWithPath: "/opt/homebrew/bin"),
            URL(fileURLWithPath: "/usr/local/bin"),
        ]
        for condaRoot in ["miniconda3/envs", "miniforge3/envs", "anaconda3/envs", "mambaforge/envs", "micromamba/envs"] {
            let envsDir = home.appendingPathComponent(condaRoot)
            if let children = try? fm.contentsOfDirectory(at: envsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for env in children { binDirs.append(env.appendingPathComponent("bin")) }
            }
        }
        binDirs += (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: String($0)) }

        var seen = Set<String>()
        for dir in binDirs {
            let key = dir.standardizedFileURL.path
            guard seen.insert(key).inserted else { continue }
            let predict = dir.appendingPathComponent("spotiflow-predict")
            guard fm.isExecutableFile(atPath: predict.path) else { continue }
            for pyName in ["python", "python3"] {
                let py = dir.appendingPathComponent(pyName)
                if fm.isExecutableFile(atPath: py.path) {
                    return py
                }
            }
        }
        return nil
    }

    /// Smart default non-DAPI fluorescence wavelengths from a loaded bundle.
    public static func nonDAPIWavelengths(in bundle: ChannelBundle?) -> [Int] {
        guard let bundle else { return [488, 637] }
        let nms = bundle.channels.compactMap(\.wavelengthNm)
        let filtered = nms.filter { $0 != 405 && $0 != 358 && $0 != 385 }
        return filtered.isEmpty ? nms : filtered
    }

    /// Preset 1: Clean single Spotiflow run (`general`, skips 405 DAPI, saves heatmaps).
    public static func singleDefaultPreset(for bundle: ChannelBundle?) -> [SpotiflowRunConfig] {
        [SpotiflowRunConfig(
            label: "general",
            modelNameOrPath: "general",
            channels: nonDAPIWavelengths(in: bundle),
            probThreshold: 0.30,
            minDistance: 1,
            subpix: true,
            saveHeatmap: true,
            device: "auto"
        )]
    }

    /// Preset 2: Multi-model A/B/C comparison batch (`general` vs `hybiss` vs `synth_complex`) on the exact same channels.
    public static func compareModelsPreset(for bundle: ChannelBundle?) -> [SpotiflowRunConfig] {
        let chs = nonDAPIWavelengths(in: bundle)
        return [
            SpotiflowRunConfig(label: "general", modelNameOrPath: "general", channels: chs, probThreshold: 0.30, minDistance: 1, saveHeatmap: true),
            SpotiflowRunConfig(label: "hybiss", modelNameOrPath: "hybiss", channels: chs, probThreshold: 0.30, minDistance: 1, saveHeatmap: true),
            SpotiflowRunConfig(label: "synth_complex", modelNameOrPath: "synth_complex", channels: chs, probThreshold: 0.30, minDistance: 1, saveHeatmap: true)
        ]
    }

    /// Preset 3: Per-channel specialized batch (one tunable Spotiflow config per non-DAPI channel).
    public static func perChannelPreset(for bundle: ChannelBundle?) -> [SpotiflowRunConfig] {
        let chs = nonDAPIWavelengths(in: bundle)
        guard !chs.isEmpty else { return singleDefaultPreset(for: bundle) }
        return chs.map { nm in
            let suggestedModel = (nm >= 560) ? "hybiss" : "general"
            return SpotiflowRunConfig(
                label: "\(nm)nm_\(suggestedModel)",
                modelNameOrPath: suggestedModel,
                channels: [nm],
                probThreshold: 0.30,
                minDistance: 1,
                saveHeatmap: true
            )
        }
    }

    /// Determines where `_spots/` should be written for the active bundle so `SpotiflowReader.discoverRuns`
    /// picks up every run automatically.
    public static func defaultSpotsDirectory(for bundle: ChannelBundle?, fallbackDirectory: URL) -> URL {
        guard let b = bundle else {
            return fallbackDirectory.appendingPathComponent("_spots", isDirectory: true)
        }
        // If we are inside a wavelength subfolder like `_405/_denoised` or `_denoised/_405`, place `_spots` at stage/projection root
        let dir = b.sourceDirectory
        let name = dir.lastPathComponent.lowercased()
        if ChannelLoader.folderWavelength(dir) != nil {
            return dir.deletingLastPathComponent().appendingPathComponent("_spots", isDirectory: true)
        }
        if name == "_corrected" || name == "_denoised" || name == "_uncorrected" {
            let parent = dir.deletingLastPathComponent()
            if ChannelLoader.folderWavelength(parent) != nil {
                return parent.deletingLastPathComponent().appendingPathComponent("_spots", isDirectory: true)
            }
        }
        return dir.appendingPathComponent("_spots", isDirectory: true)
    }

    /// Builds a complete `BatchSpec` from the currently loaded `ChannelBundle` and queued runs.
    public static func buildSpec(
        bundle: ChannelBundle,
        runs: [SpotiflowRunConfig],
        outputSpotsDir: URL? = nil,
        roiGeometries: [ROIScopeGeometry] = [],
        currentZ: Int? = nil,
        useMIP: Bool = false
    ) -> BatchSpec {
        let enabledRuns = runs.filter(\.enabled)
        let firstURL = bundle.sourceURLs.first ?? bundle.channels.first?.plane.url ?? bundle.sourceDirectory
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
                useMIP: useMIP
            )
        }
        let stem = DIPSInspector.tiffStem(of: firstURL)
        let outDir = outputSpotsDir ?? defaultSpotsDirectory(for: bundle, fallbackDirectory: bundle.sourceDirectory)
        return BatchSpec(
            outputSpotsDir: outDir.path,
            imageStem: stem,
            channels: inputs,
            runs: enabledRuns,
            multiRunSubfolders: true,
            rois: roiGeometries
        )
    }

    /// Writes the batch spec and Python driver to temporary files and returns `(scriptURL, specURL)`.
    public static func prepareExecutionFiles(spec: BatchSpec) throws -> (scriptURL: URL, specURL: URL) {
        let tmp = FileManager.default.temporaryDirectory
        let tag = UUID().uuidString.prefix(8)
        let specURL = tmp.appendingPathComponent("fieldglass-spotiflow-spec-\(tag).json")
        let scriptURL = tmp.appendingPathComponent("fieldglass-spotiflow-batch-\(tag).py")

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(spec).write(to: specURL, options: .atomic)
        try batchPythonScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        return (scriptURL, specURL)
    }

    public static func shellPreview(python: URL?, spec: BatchSpec) -> String {
        let py = python?.path ?? "python3"
        let runSummary = spec.runs.map { r -> String in
            let chStr = r.channels.isEmpty ? "non-DAPI" : r.channels.map(String.init).joined(separator: ",")
            return "\(r.safeSlug)[\(r.modelNameOrPath) @ \(chStr), p>=\(String(format: "%.2f", r.probThreshold))]"
        }.joined(separator: " + ")
        let scopeStr = spec.rois.isEmpty ? "full" : "\(spec.rois.count) ROI(s)"
        return "\(py) -u fieldglass_spotiflow_batch.py  # \(spec.runs.count) run(s) [\(scopeStr)]: \(runSummary) -> \(spec.outputSpotsDir)"
    }

    // MARK: - Self-Contained Multi-Run Spotiflow Python Driver

    private static let batchPythonScript = #"""
import json, os, sys, time
import numpy as np

def load_plane(ch):
    path = ch["filePath"]
    if ch.get("isIMS"):
        import h5py
        with h5py.File(path, "r") as f:
            rl = f["DataSet"]["ResolutionLevel 0"]
            tp = sorted(rl.keys())[0]
            ch_keys = sorted(rl[tp].keys(), key=lambda k: int(k.split()[-1]))
            c_idx = min(ch["channelIndex"], len(ch_keys) - 1)
            ds = rl[tp][ch_keys[c_idx]]["Data"]
            img_info = f["DataSetInfo"]["Image"].attrs
            raw_z = img_info.get("Z")
            if raw_z is not None:
                z_len = int(raw_z.tobytes().decode("utf-8", "ignore")) if hasattr(raw_z, "tobytes") else int(raw_z)
            else:
                z_len = ds.shape[0]
            z_len = min(z_len, ds.shape[0])
            if ch.get("useMIP") or ch.get("zIndex") is None:
                arr = np.max(ds[:z_len], axis=0)
            else:
                zi = max(0, min(z_len - 1, int(ch["zIndex"])))
                arr = ds[zi]
            return np.squeeze(np.asarray(arr))
    import tifffile
    arr = tifffile.imread(path)
    arr = np.squeeze(arr)
    if arr.ndim == 2:
        return arr
    if ch.get("isMultichannelFile"):
        c_idx = ch["channelIndex"]
        if arr.ndim == 3:
            if arr.shape[0] <= 8 and arr.shape[0] > c_idx:
                return np.asarray(arr[c_idx])
            if arr.shape[-1] <= 8 and arr.shape[-1] > c_idx:
                return np.asarray(arr[..., c_idx])
        elif arr.ndim == 4:
            # Handle (Z, C, Y, X) or (C, Z, Y, X)
            if arr.shape[1] <= 8 and arr.shape[1] > c_idx:
                vol = arr[:, c_idx, :, :]
            else:
                vol = arr[min(c_idx, arr.shape[0] - 1)]
            if ch.get("useMIP") or ch.get("zIndex") is None:
                return np.max(vol, axis=0)
            return vol[max(0, min(vol.shape[0] - 1, int(ch["zIndex"])))]
    if arr.ndim == 3:
        if ch.get("useMIP") or ch.get("zIndex") is None:
            return np.max(arr, axis=0)
        return arr[max(0, min(arr.shape[0] - 1, int(ch["zIndex"])))]
    raise ValueError(f"Unsupported array shape {arr.shape} for {path}")

def resolve_spotiflow_device(device):
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    pref = (device or "auto").lower()
    if pref != "auto":
        return pref
    try:
        import torch
        if torch.cuda.is_available():
            return "cuda"
        if hasattr(torch.backends, "mps") and torch.backends.mps.is_available() and torch.backends.mps.is_built():
            return "mps"
    except Exception:
        pass
    return "cpu"

def point_in_roi(x, y, roi):
    shape = roi.get("shape", "rect")
    if shape == "oval":
        cx = roi["x"] + roi["width"] * 0.5
        cy = roi["y"] + roi["height"] * 0.5
        rx = max(1.0, roi["width"] * 0.5)
        ry = max(1.0, roi["height"] * 0.5)
        return ((x - cx) / rx) ** 2 + ((y - cy) / ry) ** 2 <= 1.0
    if shape == "polygon" and roi.get("polygon"):
        pts = roi["polygon"]
        inside = False
        n = len(pts)
        j = n - 1
        for i in range(n):
            xi, yi = pts[i]
            xj, yj = pts[j]
            if ((yi > y) != (yj > y)) and (x < (xj - xi) * (y - yi) / ((yj - yi) + 1e-12) + xi):
                inside = not inside
            j = i
        return inside
    return True

def load_model(model_spec, device):
    from spotiflow.model import Spotiflow
    dev = resolve_spotiflow_device(device)
    kwargs = {"map_location": dev}
    if os.path.isdir(model_spec):
        return Spotiflow.from_folder(model_spec, **kwargs), dev
    return Spotiflow.from_pretrained(model_spec, **kwargs), dev

def main():
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    spec_path = sys.argv[1]
    with open(spec_path, "r", encoding="utf-8") as f:
        spec = json.load(f)

    out_root = spec["outputSpotsDir"]
    os.makedirs(out_root, exist_ok=True)
    stem = spec["imageStem"]
    channels = spec["channels"]
    runs = spec["runs"]
    rois = spec.get("rois") or []
    use_subfolders = bool(spec.get("multiRunSubfolders", len(runs) > 1))

    print(f"[Fieldglass Spotiflow] Starting {len(runs)} run(s) · scope={'full' if not rois else f'{len(rois)} ROI(s)'} -> {out_root}", flush=True)
    plane_cache = {}
    total_t0 = time.time()

    for r_idx, run in enumerate(runs, 1):
        model_spec = run["modelNameOrPath"]
        label = run.get("label") or os.path.basename(model_spec)
        slug = "".join(c if (c.isalnum() or c in "_-") else "_" for c in label.lower()).strip("_-") or f"run_{r_idx}"
        prob_thresh = float(run.get("probThreshold", 0.30))
        min_dist = int(run.get("minDistance", 1))
        subpix = bool(run.get("subpix", True))
        save_hm = bool(run.get("saveHeatmap", True))
        device = run.get("device", "auto")
        req_chs = set(run.get("channels") or [])

        selected = []
        for ch in channels:
            nm = ch.get("wavelengthNm")
            if req_chs:
                if (nm is not None and nm in req_chs) or (nm is None and (ch.get("channelIndex", -1) + 1) in req_chs):
                    selected.append(ch)
            else:
                if nm not in (405, 358, 385):
                    selected.append(ch)
        if not selected and channels:
            selected = [channels[0]]

        # Always isolate Fieldglass Spotiflow runs into a non-colliding named subfolder so existing
        # DIPS _spots/*.csv files and prior Spotiflow runs are NEVER overwritten.
        effective_label = label
        if use_subfolders:
            cand = os.path.join(out_root, slug)
            if os.path.isdir(cand) and any(not e.startswith(".") for e in os.listdir(cand)):
                n = 2
                while True:
                    next_cand = os.path.join(out_root, f"{slug}_{n}")
                    if not (os.path.isdir(next_cand) and any(not e.startswith(".") for e in os.listdir(next_cand))):
                        run_dir = next_cand
                        effective_label = f"{label}_{n}"
                        print(f"[Fieldglass Spotiflow] Preserved existing run '{slug}' — writing new run to {os.path.basename(run_dir)}/", flush=True)
                        break
                    n += 1
            else:
                run_dir = cand
        elif os.path.isdir(out_root) and any(e.lower().endswith(".csv") for e in os.listdir(out_root)):
            n = 1
            while True:
                sub_name = slug if n == 1 else f"{slug}_{n}"
                cand = os.path.join(out_root, sub_name)
                if not (os.path.isdir(cand) and any(not e.startswith(".") for e in os.listdir(cand))):
                    run_dir = cand
                    effective_label = label if n == 1 else f"{label}_{n}"
                    print(f"[Fieldglass Spotiflow] Protected existing DIPS spots in {out_root} — writing to {sub_name}/", flush=True)
                    break
                n += 1
        else:
            run_dir = out_root
        os.makedirs(run_dir, exist_ok=True)

        print(f"\n=== [{r_idx}/{len(runs)}] Run '{effective_label}' · model={model_spec} · p>={prob_thresh:.2f} · min_dist={min_dist} ===", flush=True)
        t_model = time.time()
        model, active_dev = load_model(model_spec, device)
        print(f"    Model ready on {active_dev} in {time.time() - t_model:.2f}s", flush=True)

        records = []
        for ch in selected:
            nm = ch.get("wavelengthNm")
            ch_tag = f"ch{nm}" if nm else f"ch{ch['channelIndex'] + 1}"
            cache_key = (ch["filePath"], ch["channelIndex"], ch.get("zIndex"), ch.get("useMIP"))
            if cache_key not in plane_cache:
                plane_cache[cache_key] = load_plane(ch)
            im = plane_cache[cache_key]
            full_h, full_w = im.shape[:2]

            t0 = time.time()
            all_rows = []
            full_hm = np.zeros((full_h, full_w), dtype=np.float32) if (save_hm and rois) else None
            hm_path = None

            if rois:
                for roi in rois:
                    x0 = max(0, min(full_w - 1, int(roi["x"])))
                    y0 = max(0, min(full_h - 1, int(roi["y"])))
                    cw = max(8, min(full_w - x0, int(roi["width"])))
                    ch_h = max(8, min(full_h - y0, int(roi["height"])))
                    sub = im[y0:y0+ch_h, x0:x0+cw]
                    pts, details = model.predict(sub, prob_thresh=prob_thresh, min_distance=min_dist, subpix=subpix)
                    probs = details.prob if (hasattr(details, "prob") and details.prob is not None) else np.ones(len(pts), dtype=np.float32)
                    for (sy, sx), p in zip(pts, probs):
                        gx = float(sx) + x0
                        gy = float(sy) + y0
                        if point_in_roi(gx, gy, roi):
                            all_rows.append((gx, gy, float(p)))
                    if full_hm is not None and hasattr(details, "heatmap") and details.heatmap is not None:
                        hm_sub = np.asarray(details.heatmap, dtype=np.float32)
                        if hm_sub.shape == (ch_h, cw):
                            full_hm[y0:y0+ch_h, x0:x0+cw] = np.maximum(full_hm[y0:y0+ch_h, x0:x0+cw], hm_sub)
                if full_hm is not None:
                    import tifffile
                    hm_name = f"{stem}_{ch_tag}_spots_heatmap.tif"
                    hm_path = os.path.join(run_dir, hm_name)
                    tifffile.imwrite(hm_path, np.clip(full_hm * 65535.0, 0, 65535).astype(np.uint16), compression="zlib")
            else:
                pts, details = model.predict(im, prob_thresh=prob_thresh, min_distance=min_dist, subpix=subpix)
                probs = details.prob if (hasattr(details, "prob") and details.prob is not None) else np.ones(len(pts), dtype=np.float32)
                for (y, x), p in zip(pts, probs):
                    all_rows.append((float(x), float(y), float(p)))
                if save_hm and hasattr(details, "heatmap") and details.heatmap is not None:
                    import tifffile
                    hm = np.clip(np.asarray(details.heatmap, dtype=np.float32) * 65535.0, 0, 65535).astype(np.uint16)
                    hm_name = f"{stem}_{ch_tag}_spots_heatmap.tif"
                    hm_path = os.path.join(run_dir, hm_name)
                    tifffile.imwrite(hm_path, hm, compression="zlib")

            csv_name = f"{stem}_{ch_tag}_spots.csv"
            csv_path = os.path.join(run_dir, csv_name)
            with open(csv_path, "w", encoding="utf-8") as cf:
                cf.write("x_px,y_px,confidence,channel,model,run\n")
                for gx, gy, p in all_rows:
                    cf.write(f"{gx:.3f},{gy:.3f},{p:.5f},{nm or ''},{model_spec},{effective_label}\n")

            dt = time.time() - t0
            print(f"    {ch['label']}: {len(all_rows):,} spots ({dt:.2f}s on {active_dev}) -> {csv_name}", flush=True)
            records.append({
                "channel": nm,
                "label": ch["label"],
                "n_spots": int(len(all_rows)),
                "csv": csv_name,
                "heatmap": os.path.basename(hm_path) if hm_path else None,
                "elapsed_sec": round(dt, 3)
            })

        summary = {
            "run_label": effective_label,
            "model": model_spec,
            "prob_thresh": prob_thresh,
            "min_distance": min_dist,
            "subpix": subpix,
            "device": active_dev,
            "roi_count": len(rois),
            "total_spots": sum(r["n_spots"] for r in records),
            "records": records
        }
        with open(os.path.join(run_dir, "summary_spots.json"), "w", encoding="utf-8") as sf:
            json.dump(summary, sf, indent=2)

    print(f"\n[Fieldglass Spotiflow] Complete: {len(runs)} run(s) finished in {time.time() - total_t0:.2f}s", flush=True)

if __name__ == "__main__":
    main()
"""#
}
