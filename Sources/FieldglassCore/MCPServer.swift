import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Native Swift 6 Model Context Protocol (MCP 2024-11-05) Server over JSON-RPC 2.0 stdio

/// Zero-dependency, pure-Swift MCP server built directly into `FieldglassCore` (`fieldglass --mcp`).
/// Enables Claude Desktop, Claude Code, Cursor, Antigravity, Orca, Gemini CLI, and any MCP client to
/// inspect 16-bit microscopy stacks, render visual previews (returning base64 PNGs for multimodal vision),
/// measure multi-channel ROIs, run ImageJ auto-thresholding & particle counting, compute 2D colocalization,
/// audit DIPS stitching seams & Spotiflow spots, inspect/adjudicate `.fgspatial` spatial omics bundles,
/// author ImageJ `RoiSet.zip` archives, and open results live in `/Applications/Fieldglass.app`.
public enum FieldglassMCPServer {
    public static let protocolVersion = "2024-11-05"
    public static let serverName = "fieldglass"
    public static let serverVersion = "1.4.0"

    private static let maxContentLengthBytes = 64_000_000
    private static let maxHeaderBlockBytes = 65_536

    private enum StdioFramingMode {
        case newline
        case contentLength
    }

    private enum HeaderParseResult {
        case valid(Int)
        case invalid(String)
    }

    /// Runs the blocking JSON-RPC 2.0 stdio event loop (`fieldglass --mcp`), supporting both
    /// newline-delimited JSON and `Content-Length:` framed streams while matching client framing.
    public static func runStdioLoop() -> Int32 {
        let stdin = FileHandle.standardInput
        let stdout = FileHandle.standardOutput
        var buffer = Data()

        while true {
            let chunk = stdin.availableData
            if chunk.isEmpty {
                drainStdioFrames(buffer: &buffer, isEOF: true) { stdout.write($0) }
                break
            }
            buffer.append(chunk)
            drainStdioFrames(buffer: &buffer, isEOF: false) { stdout.write($0) }
        }
        return 0
    }

    private static func formatStdioResponse(_ response: Data, framing: StdioFramingMode) -> Data {
        switch framing {
        case .newline:
            var out = response
            out.append(0x0A)
            return out
        case .contentLength:
            var out = Data("Content-Length: \(response.count)\r\n\r\n".utf8)
            out.append(response)
            return out
        }
    }

    private static func trimASCIIWhitespace(_ data: Data) -> Data {
        var start = data.startIndex
        var end = data.endIndex
        while start < end {
            let b = data[start]
            if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                start = data.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = data.index(before: end)
            let b = data[prev]
            if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                end = prev
            } else {
                break
            }
        }
        return Data(data[start..<end])
    }

    private static func looksLikeHeaderLine(_ line: Data) -> Bool {
        guard let colonIdx = line.firstIndex(of: 0x3A) else { return false }
        let nameSlice = line[line.startIndex..<colonIdx]
        guard !nameSlice.isEmpty,
              let first = nameSlice.first,
              (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) else {
            return false
        }
        for b in nameSlice {
            let isAlpha = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
            let isDigit = (b >= 0x30 && b <= 0x39)
            if !isAlpha && !isDigit && b != 0x2D {
                return false
            }
        }
        return true
    }

    private static func parseContentLengthHeader(_ headerData: Data) -> HeaderParseResult {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .invalid("non-UTF-8 header block")
        }
        var parsedLength: Int?
        let rawLines = headerText.split(separator: "\n", omittingEmptySubsequences: false)
        for rawLine in rawLines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid("malformed header line")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                guard !value.isEmpty,
                      value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      let len = Int(value),
                      len >= 0,
                      len <= maxContentLengthBytes else {
                    return .invalid("invalid Content-Length value")
                }
                if let existing = parsedLength, existing != len {
                    return .invalid("conflicting Content-Length headers")
                }
                parsedLength = len
            }
        }
        guard let length = parsedLength else {
            return .invalid("missing Content-Length header")
        }
        return .valid(length)
    }

    internal static func drainStdioFrames(buffer: inout Data, isEOF: Bool, write: (Data) -> Void) {
        let crlf2 = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let lf2 = Data([0x0A, 0x0A])

        while true {
            while let first = buffer.first, first == 0x0D || first == 0x0A {
                buffer.removeFirst()
            }
            guard !buffer.isEmpty else { return }

            guard let firstNL = buffer.firstIndex(of: 0x0A) else {
                if isEOF {
                    let trimmed = trimASCIIWhitespace(buffer)
                    buffer.removeAll(keepingCapacity: false)
                    if !trimmed.isEmpty, let response = handleRequestData(trimmed) {
                        write(formatStdioResponse(response, framing: .newline))
                    }
                }
                return
            }

            let firstLineRaw = Data(buffer[buffer.startIndex..<firstNL])
            let firstLine = firstLineRaw.last == 0x0D ? Data(firstLineRaw.dropLast()) : firstLineRaw

            if looksLikeHeaderLine(firstLine) {
                let rCRLF = buffer.range(of: crlf2)
                let rLF = buffer.range(of: lf2)
                let sepRange: Range<Data.Index>? = {
                    switch (rCRLF, rLF) {
                    case let (a?, b?): return a.lowerBound <= b.lowerBound ? a : b
                    case let (a?, nil): return a
                    case let (nil, b?): return b
                    case (nil, nil): return nil
                    }
                }()

                guard let sep = sepRange else {
                    if buffer.count > maxHeaderBlockBytes || isEOF {
                        buffer.removeAll(keepingCapacity: false)
                        if let err = encodeJSON(errorResponse(id: NSNull(), code: -32600, message: "Invalid Request: incomplete or oversized header block")) {
                            write(formatStdioResponse(err, framing: .contentLength))
                        }
                    }
                    return
                }

                let headerData = Data(buffer[buffer.startIndex..<sep.lowerBound])
                let bodyStart = sep.upperBound
                switch parseContentLengthHeader(headerData) {
                case .invalid(let reason):
                    buffer.removeSubrange(buffer.startIndex..<bodyStart)
                    if let err = encodeJSON(errorResponse(id: NSNull(), code: -32600, message: "Invalid Request: \(reason)")) {
                        write(formatStdioResponse(err, framing: .contentLength))
                    }
                    continue

                case .valid(let length):
                    let headerAndSepCount = buffer.distance(from: buffer.startIndex, to: bodyStart)
                    let (frameEndOffset, overflow) = headerAndSepCount.addingReportingOverflow(length)
                    if overflow || length < 0 || length > maxContentLengthBytes {
                        buffer.removeSubrange(buffer.startIndex..<bodyStart)
                        if let err = encodeJSON(errorResponse(id: NSNull(), code: -32600, message: "Invalid Request: Content-Length out of range")) {
                            write(formatStdioResponse(err, framing: .contentLength))
                        }
                        continue
                    }
                    let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
                    guard available >= length else {
                        if isEOF {
                            let partial = trimASCIIWhitespace(Data(buffer[bodyStart..<buffer.endIndex]))
                            buffer.removeAll(keepingCapacity: false)
                            if !partial.isEmpty, let response = handleRequestData(partial) {
                                write(formatStdioResponse(response, framing: .contentLength))
                            }
                        }
                        return
                    }
                    let bodyEnd = buffer.index(buffer.startIndex, offsetBy: frameEndOffset)
                    let payload = Data(buffer[bodyStart..<bodyEnd])
                    buffer.removeSubrange(buffer.startIndex..<bodyEnd)
                    if let response = handleRequestData(payload) {
                        write(formatStdioResponse(response, framing: .contentLength))
                    }
                }
            } else {
                buffer.removeSubrange(buffer.startIndex...firstNL)
                let trimmed = trimASCIIWhitespace(firstLine)
                guard !trimmed.isEmpty else { continue }
                if let response = handleRequestData(trimmed) {
                    write(formatStdioResponse(response, framing: .newline))
                }
            }
        }
    }

    /// Processes a single JSON-RPC 2.0 request frame and returns the serialized JSON response (`nil` for notifications).
    public static func handleRequestData(_ data: Data) -> Data? {
        let parsedJSON: Any
        do {
            parsedJSON = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            return encodeJSON(errorResponse(id: NSNull(), code: -32700, message: "Parse error: invalid JSON"))
        }
        guard let obj = parsedJSON as? [String: Any] else {
            return encodeJSON(errorResponse(id: NSNull(), code: -32600, message: "Invalid Request: expected JSON object"))
        }
        let id = obj["id"]
        guard let method = obj["method"] as? String else {
            return encodeJSON(errorResponse(id: id ?? NSNull(), code: -32600, message: "Invalid Request: missing method"))
        }
        let params = (obj["params"] as? [String: Any]) ?? [:]

        // JSON-RPC 2.0: ONLY messages without `id` are notifications and receive no response.
        guard let reqID = id else {
            return nil
        }

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": protocolVersion,
                "capabilities": [
                    "tools": ["listChanged": false],
                    "prompts": ["listChanged": false],
                    "resources": ["subscribe": false, "listChanged": false],
                ],
                "serverInfo": [
                    "name": serverName,
                    "version": serverVersion,
                ],
                "instructions": "Fieldglass native macOS microscopy & spatial omics MCP server. Use inspect_image to inspect .ims, OME-TIFF/BigTIFF, OME-Zarr, .npy, .nrrd, or .fgspatial files; render_preview to visually see fluorescence data; measure_rois, threshold_and_particles, and colocalization for quantitative 16-bit analysis; and open_in_fieldglass to hand off visually to the user.",
            ]
            return encodeJSON(okResponse(id: reqID, result: result))

        case "ping":
            return encodeJSON(okResponse(id: reqID, result: [:]))

        case "tools/list":
            return encodeJSON(okResponse(id: reqID, result: ["tools": toolDefinitions()]))

        case "tools/call":
            guard let name = params["name"] as? String else {
                return encodeJSON(errorResponse(id: reqID, code: -32602, message: "Missing tool name"))
            }
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            let toolResult = callTool(name: name, arguments: args)
            return encodeJSON(okResponse(id: reqID, result: toolResult))

        case "prompts/list":
            return encodeJSON(okResponse(id: reqID, result: ["prompts": promptDefinitions()]))

        case "prompts/get":
            guard let name = params["name"] as? String else {
                return encodeJSON(errorResponse(id: reqID, code: -32602, message: "Missing prompt name"))
            }
            let args = (params["arguments"] as? [String: String]) ?? [:]
            guard let prompt = getPrompt(name: name, arguments: args) else {
                return encodeJSON(errorResponse(id: reqID, code: -32602, message: "Unknown prompt: \(name)"))
            }
            return encodeJSON(okResponse(id: reqID, result: prompt))

        case "resources/list":
            let resources: [[String: Any]] = [
                [
                    "uri": "fieldglass://capabilities",
                    "name": "Fieldglass Supported Formats & Capabilities",
                    "mimeType": "application/json",
                    "description": "Machine-readable summary of supported microscopy formats, Fiji interop, and analysis engines.",
                ]
            ]
            return encodeJSON(okResponse(id: reqID, result: ["resources": resources]))

        case "resources/read":
            let uri = (params["uri"] as? String) ?? ""
            if uri == "fieldglass://capabilities" {
                let caps: [String: Any] = [
                    "server": serverName,
                    "version": serverVersion,
                    "maxMetalChannels": 12,
                    "formats": ["ims", "tif", "tiff", "btf", "tf8", "qptiff", "svs", "zarr", "npy", "nrrd", "png", "jpg", "webp", "heic", "czi", "nd2", "lif", "fgspatial", "fgproject", "roi", "lut"],
                    "autoThresholdMethods": AutoThresholdMethod.allCases.map(\.rawValue),
                    "zProjectionModes": ZProjectionKind.allCases.map(\.rawValue),
                    "installedFijiLUTCount": FijiLUTLibrary.installedLUTs().count,
                ]
                let jsonText = prettyJSON(caps)
                return encodeJSON(okResponse(id: reqID, result: [
                    "contents": [["uri": uri, "mimeType": "application/json", "text": jsonText]]
                ]))
            }
            return encodeJSON(errorResponse(id: reqID, code: -32602, message: "Unknown resource URI: \(uri)"))

        default:
            return encodeJSON(errorResponse(id: reqID, code: -32601, message: "Method not found: \(method)"))
        }
    }

    /// Generates a ready-to-paste MCP client JSON configuration snippet (Claude Desktop / Cursor / Antigravity / .mcp.json).
    public static func sampleClientConfigJSON(executablePath: String = "/Applications/Fieldglass.app/Contents/MacOS/Fieldglass") -> String {
        let cfg: [String: Any] = [
            "mcpServers": [
                "fieldglass": [
                    "command": executablePath,
                    "args": ["--mcp"],
                ]
            ]
        ]
        return prettyJSON(cfg)
    }

    // MARK: - Tool Schema Definitions

    public static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "inspect_image",
                "description": "Inspect any microscopy image, folder, OME-Zarr, .ims, .npy, .nrrd, or TIFF stack. Returns dimensions, calibration (µm/px), Z/T hyperstack info, per-channel 16-bit percentiles/saturation/Smart window, DIPS stages, masks, stitch seams, and Spotiflow spot counts.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute path to image file, OME-Zarr directory, or DIPS folder."],
                        "z": ["type": "integer", "description": "Optional 0-based Z slice index."],
                        "t": ["type": "integer", "description": "Optional 0-based time frame index."],
                        "mip": ["type": "boolean", "description": "Compute Z-projection across all Z slices (default false)."],
                    ],
                    "required": ["path"],
                ],
            ],
            [
                "name": "render_preview",
                "description": "Render a publication-grade composite, Split-Channel Grid, or Signed Residual PNG preview (optionally cropped, MIP-projected, with scale bar, masks, seams, or Display Recipe). Returns the output file path and optional inline base64 PNG image so vision-capable AI agents can inspect the image directly.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute path to microscopy image or folder."],
                        "output_png": ["type": "string", "description": "Optional destination .png path (uses temporary file if omitted)."],
                        "mode": ["type": "string", "enum": ["composite", "grid", "residual"], "description": "Render layout (default: composite)."],
                        "partner_path": ["type": "string", "description": "Partner image path (required for mode='residual')."],
                        "diff_gain": ["type": "number", "description": "Residual gain multiplier (1-10, default 3.0)."],
                        "mip": ["type": "boolean", "description": "Compute Max Intensity Projection across Z."],
                        "z": ["type": "integer", "description": "Optional 0-based Z slice."],
                        "t": ["type": "integer", "description": "Optional 0-based time frame index."],
                        "scale_bar": ["type": "boolean", "description": "Burn calibrated micrometer scale bar (default true)."],
                        "masks": ["type": "boolean", "description": "Burn segmentation masks if present."],
                        "seams": ["type": "boolean", "description": "Burn DIPS stitching seam corridors if present."],
                        "clip": ["type": "boolean", "description": "Burn 3-state HiLo + 65535 clipping diagnostic."],
                        "crop": [
                            "type": "object",
                            "description": "Optional pixel crop box {x, y, width, height} (integer or floating-point pixel coordinates).",
                            "properties": [
                                "x": ["type": "number"], "y": ["type": "number"],
                                "width": ["type": "number"], "height": ["type": "number"],
                            ],
                        ],
                        "recipe_path": ["type": "string", "description": "Optional .fieldglass.json Display Recipe path."],
                        "return_image": ["type": "boolean", "description": "Include inline base64 PNG preview (<=1024px) for multimodal AI vision (default true)."],
                    ],
                    "required": ["path"],
                ],
            ],
            [
                "name": "measure_rois",
                "description": "Quantify exact raw 16-bit intensity & morphology statistics (Area µm², Perimeter, Centroid, Mean, StdDev, Median, Min, Max, IntDen, RawIntDen) across all primary (and optional partner) channels for ImageJ .roi/RoiSet.zip files or inline ROI definitions.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute path to primary image."],
                        "partner_path": ["type": "string", "description": "Optional equal-dimension partner image path."],
                        "roi_file": ["type": "string", "description": "Optional path to ImageJ .roi or RoiSet.zip file."],
                        "rois": [
                            "type": "array",
                            "description": "Optional inline ROI definitions [{name, type, bounds?, points?}].",
                            "items": ["type": "object"],
                        ],
                        "format": ["type": "string", "enum": ["json", "tsv", "csv"], "description": "Output format (default json)."],
                    ],
                    "required": ["path"],
                ],
            ],
            [
                "name": "threshold_and_particles",
                "description": "Run ImageJ auto-thresholding (Otsu, Triangle, Yen, Li, Moments) or manual uint16 thresholding plus 8-connected particle analysis on any channel, optionally scoped to an ROI and optionally exporting detected particles as a Fiji RoiSet.zip.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute path to image."],
                        "channel": ["type": "integer", "description": "0-based channel index (default 0)."],
                        "method": ["type": "string", "enum": ["otsu", "triangle", "yen", "li", "moments", "manual"], "description": "Thresholding algorithm (default otsu)."],
                        "lower": ["type": "integer", "description": "Manual lower uint16 threshold (used when method='manual')."],
                        "upper": ["type": "integer", "description": "Manual upper uint16 threshold (default 65535)."],
                        "min_area_px": ["type": "integer", "description": "Minimum connected-component area in pixels (default 4)."],
                        "roi": [
                            "type": "object",
                            "description": "Optional crop box {x, y, width, height} restricting threshold & particle counting.",
                        ],
                        "export_roiset_zip": ["type": "string", "description": "Optional output path to write detected particle bounding boxes as Fiji RoiSet.zip."],
                    ],
                    "required": ["path"],
                ],
            ],
            [
                "name": "colocalization",
                "description": "Compute 2-channel quantitative colocalization (Pearson's r, Pearson > Costes, Manders M1/M2, Li's ICQ, Costes auto-thresholds, and linear regression) between two channels of an image OR cross-modality against a partner image, optionally scoped to an ROI.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute path to primary image."],
                        "channel_a": ["type": "integer", "description": "0-based Channel A index (default 0)."],
                        "channel_b": ["type": "integer", "description": "0-based Channel B index (default 1, or 0 if partner_path is set)."],
                        "partner_path": ["type": "string", "description": "Optional registered partner image path for cross-modality colocalization."],
                        "roi": ["type": "object", "description": "Optional ROI box {x, y, width, height}."],
                    ],
                    "required": ["path"],
                ],
            ],
            [
                "name": "inspect_stitch_seams",
                "description": "Audit DIPS stitching_metadata.json (coords-v2 / Huber IRLS global placement) for a stitched image or folder, reporting tile layout, seam residuals, worst seams, and confidence scores.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute path to stitched TIFF or DIPS folder."],
                    ],
                    "required": ["path"],
                ],
            ],
            [
                "name": "inspect_spotiflow",
                "description": "Inspect Spotiflow subpixel detections (_spots/*_spots.csv) associated with an image, _spots directory, or explicit CSV path: spot counts per channel, passing threshold counts, probability quantiles, and top cells.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute path to image, DIPS folder, _spots directory, or explicit spot .csv file."],
                        "threshold": ["type": "number", "description": "Probability threshold (default 0.5)."],
                    ],
                    "required": ["path"],
                ],
            ],
            [
                "name": "inspect_spatial_bundle",
                "description": "Inspect a cross-modality .fgspatial Spatial Companion bundle (e.g. Xenium + Dragonfly confocal): manifest, registration method/residuals, Z-alignment, dual-mask split/merge diff, top fragile cells, top reassigned genes, priority ROIs, and adjudications.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "bundle_path": ["type": "string", "description": "Absolute path to .fgspatial directory."],
                    ],
                    "required": ["bundle_path"],
                ],
            ],
            [
                "name": "record_spatial_adjudication",
                "description": "Persist a structured cell adjudication verdict (genuine, overlap, merge, expand, reg_err, unresolved) to a .fgspatial bundle's adjudications log.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "bundle_path": ["type": "string", "description": "Absolute path to .fgspatial directory."],
                        "cell_id_a": ["type": "integer", "description": "32-bit cell ID in Mask A."],
                        "cell_id_b": ["type": "integer", "description": "Optional 32-bit cell ID in Mask B."],
                        "verdict": ["type": "string", "enum": ["genuine_coexpression", "vertical_overlap", "seg_merge", "seg_expansion", "reg_error", "unresolved", "genuine", "overlap", "merge", "expand", "reg_err"]],
                        "note": ["type": "string", "description": "Analyst or AI agent evidence note."],
                    ],
                    "required": ["bundle_path", "cell_id_a", "verdict"],
                ],
            ],
            [
                "name": "create_imagej_rois",
                "description": "Create a lossless binary ImageJ .roi or RoiSet.zip archive from structured ROI coordinates (rect, oval, polygon, line, point) ready for Fieldglass and Fiji.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "output_path": ["type": "string", "description": "Destination .roi or .zip path."],
                        "rois": ["type": "array", "description": "Array of ROI objects {name, type, bounds?, points?, color_hex?}.", "items": ["type": "object"]],
                    ],
                    "required": ["output_path", "rois"],
                ],
            ],
            [
                "name": "list_fiji_luts",
                "description": "List all ImageJ/Fiji .lut lookup tables discovered in /Applications/Fiji.app/luts/ and ~/Library/Application Support/Fieldglass/LUTs/.",
                "inputSchema": ["type": "object", "properties": [:]],
            ],
            [
                "name": "open_in_fieldglass",
                "description": "Open an image, folder, OME-Zarr, .fgspatial bundle, .fgproject workspace, or .roi/RoiSet.zip directly in the live native macOS Fieldglass darkroom app for interactive human inspection.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute path to open in Fieldglass.app."],
                        "quickview": ["type": "boolean", "description": "Open in floating QuickView HUD instead of main window (default false)."],
                    ],
                    "required": ["path"],
                ],
            ],
        ]
    }

    // MARK: - Prompt Definitions

    private static func promptDefinitions() -> [[String: Any]] {
        [
            [
                "name": "microscopy_qc_audit",
                "description": "Run a comprehensive quantitative + visual microscopy QC audit (saturation, calibration, stitch seams, segmentation, and composite preview) on a file or DIPS folder.",
                "arguments": [
                    ["name": "path", "description": "Path to microscopy file or DIPS folder", "required": true],
                ],
            ],
            [
                "name": "quantify_regions_and_coloc",
                "description": "Segment foreground with auto-thresholding, count particles, measure multi-channel raw 16-bit intensities, and compute Costes 2D colocalization.",
                "arguments": [
                    ["name": "path", "description": "Path to multichannel fluorescence image", "required": true],
                ],
            ],
            [
                "name": "spatial_reimaging_forensics",
                "description": "Audit a paired spatial transcriptomics + confocal re-imaging .fgspatial bundle for registration error, dual-mask bleed-through, and top priority ROIs.",
                "arguments": [
                    ["name": "bundle_path", "description": "Path to .fgspatial directory", "required": true],
                ],
            ],
        ]
    }

    private static func getPrompt(name: String, arguments: [String: String]) -> [String: Any]? {
        switch name {
        case "microscopy_qc_audit":
            let p = arguments["path"] ?? "<path>"
            return [
                "description": "Comprehensive microscopy QC audit via Fieldglass MCP",
                "messages": [[
                    "role": "user",
                    "content": [
                        "type": "text",
                        "text": "Audit the microscopy dataset at `\(p)` using Fieldglass MCP tools: (1) call `inspect_image` to check bit depth, calibration, per-channel saturation (clipped65535), and DIPS stages; (2) call `inspect_stitch_seams` and `inspect_spotiflow` if present; (3) call `render_preview` with `scale_bar: true` to visually inspect the fluorescence image; (4) summarize any QC issues concisely.",
                    ],
                ]],
            ]
        case "quantify_regions_and_coloc":
            let p = arguments["path"] ?? "<path>"
            return [
                "description": "Quantitative threshold, particle, ROI measurement & colocalization workflow",
                "messages": [[
                    "role": "user",
                    "content": [
                        "type": "text",
                        "text": "Quantify `\(p)` using Fieldglass MCP: (1) call `inspect_image` to identify channels; (2) call `threshold_and_particles` (method='otsu' or 'triangle') to measure % area and count objects; (3) call `colocalization` across the relevant channel pair; (4) report calibrated metrics cleanly.",
                    ],
                ]],
            ]
        case "spatial_reimaging_forensics":
            let p = arguments["bundle_path"] ?? "<bundle.fgspatial>"
            return [
                "description": "Cross-modality spatial transcriptomics + confocal re-imaging audit",
                "messages": [[
                    "role": "user",
                    "content": [
                        "type": "text",
                        "text": "Audit the `.fgspatial` bundle at `\(p)`: (1) call `inspect_spatial_bundle` to examine registration residuals, Z-alignment, dual-mask splits/merges, top fragile cells, and top reassigned genes; (2) summarize the highest-priority ambiguous regions; (3) offer to open the bundle live via `open_in_fieldglass`.",
                    ],
                ]],
            ]
        default:
            return nil
        }
    }

    // MARK: - Tool Dispatcher

    public static func callTool(name: String, arguments args: [String: Any]) -> [String: Any] {
        do {
            switch name {
            case "inspect_image":
                return try toolInspectImage(args)
            case "render_preview":
                return try toolRenderPreview(args)
            case "measure_rois":
                return try toolMeasureROIs(args)
            case "threshold_and_particles":
                return try toolThresholdAndParticles(args)
            case "colocalization":
                return try toolColocalization(args)
            case "inspect_stitch_seams":
                return try toolInspectStitchSeams(args)
            case "inspect_spotiflow":
                return try toolInspectSpotiflow(args)
            case "inspect_spatial_bundle":
                return try toolInspectSpatialBundle(args)
            case "record_spatial_adjudication":
                return try toolRecordAdjudication(args)
            case "create_imagej_rois":
                return try toolCreateImageJROIs(args)
            case "list_fiji_luts":
                let luts = FijiLUTLibrary.installedLUTs()
                return textResult(prettyJSON([
                    "count": luts.count,
                    "luts": luts.map { ["name": $0.name, "path": $0.sourceURL?.path ?? "builtin"] },
                ]))
            case "open_in_fieldglass":
                return try toolOpenInFieldglass(args)
            default:
                return errorResult("Unknown tool '\(name)'")
            }
        } catch {
            return errorResult(error.localizedDescription)
        }
    }

    // MARK: - Tool Implementations

    private static func resolvePath(_ args: [String: Any], key: String = "path") throws -> URL {
        guard let raw = args[key] as? String, !raw.isEmpty else {
            throw FieldglassError.emptyInput
        }
        let expanded = (raw as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FieldglassError.fileUnreadable(url, "Path does not exist: \(url.path)")
        }
        return url
    }

    private static func toolInspectImage(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args)
        if SpatialCompanionLoader.isSpatialBundle(url) {
            return try toolInspectSpatialBundle(["bundle_path": url.path])
        }
        let z: Int?
        if let rawZ = args["z"], !(rawZ is NSNull) {
            guard let parsed = parseStrictInt(rawZ), parsed >= 0 else {
                return errorResult("Invalid z: expected a non-negative integer.")
            }
            z = parsed
        } else {
            z = nil
        }
        let t: Int
        if let rawT = args["t"], !(rawT is NSNull) {
            guard let parsed = parseStrictInt(rawT), parsed >= 0 else {
                return errorResult("Invalid t: expected a non-negative integer.")
            }
            t = parsed
        } else {
            t = 0
        }
        let mip = (args["mip"] as? Bool) ?? false
        let bundle = try ChannelLoader.load(urls: [url], zIndex: z, tIndex: t, mip: mip)
        let channelsJSON: [[String: Any]] = bundle.channels.map { ch in
            var d: [String: Any] = [
                "index": ch.index,
                "label": ch.label,
                "min": Int(ch.stats.minValue),
                "p01": Int(ch.stats.p01),
                "median": Int(ch.stats.median),
                "p99": Int(ch.stats.p99),
                "max": Int(ch.stats.maxValue),
                "clipped65535": ch.stats.clippedHighCount,
                "smartWindow": [Int(ch.stats.smartBlack), Int(ch.stats.smartWhite)],
                "tint": ch.display.tint.name,
                "hasRawSibling": ch.hasMatchingRawSibling,
            ]
            if let nm = ch.wavelengthNm { d["wavelengthNm"] = nm }
            return d
        }
        var out: [String: Any] = [
            "title": bundle.title,
            "path": url.path,
            "format": bundle.fileFormat ?? (bundle.isStandardRGB ? "RGB" : "TIFF"),
            "width": bundle.width,
            "height": bundle.height,
            "overviewDownsampleFactor": bundle.overviewDownsampleFactor,
            "isStandardRGB": bundle.isStandardRGB,
            "isLabelMask": bundle.isLabelMask,
            "physicalSizeXUm": bundle.physicalSizeXUm as Any,
            "physicalSizeYUm": bundle.effectivePhysicalSizeYUm as Any,
            "channels": channelsJSON,
            "maskCellCount": bundle.maskCellCount,
            "dipsStages": bundle.dipsStages.map(\.displayName),
            "stitchSeamCount": bundle.stitchOverlay?.seams.count ?? 0,
            "spotiflowSpotCount": bundle.spotiflow?.spots.count ?? 0,
        ]
        if let origW = bundle.originalWidth, let origH = bundle.originalHeight {
            out["originalDimensions"] = [origW, origH]
        }
        if let dims = bundle.stackDimensions {
            out["stackDimensions"] = [
                "sizeC": dims.sizeC, "sizeZ": dims.sizeZ, "sizeT": dims.sizeT,
                "currentZ": dims.currentZ, "currentT": dims.currentT,
                "isMIP": dims.isMIP, "spacingZUm": dims.spacingZUm as Any,
            ]
        }
        return textResult(prettyJSON(out))
    }

    private static func toolRenderPreview(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args)
        let mode: String
        if let rawMode = args["mode"], !(rawMode is NSNull) {
            guard let modeStr = rawMode as? String else {
                return errorResult("Invalid mode: expected one of composite, grid, residual.")
            }
            let normalizedMode = modeStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["composite", "grid", "residual"].contains(normalizedMode) else {
                return errorResult("Invalid mode '\(modeStr)': expected one of composite, grid, residual.")
            }
            mode = normalizedMode
        } else {
            mode = "composite"
        }
        let z: Int?
        if let rawZ = args["z"], !(rawZ is NSNull) {
            guard let parsed = parseStrictInt(rawZ), parsed >= 0 else {
                return errorResult("Invalid z: expected a non-negative integer.")
            }
            z = parsed
        } else {
            z = nil
        }
        let t: Int
        if let rawT = args["t"], !(rawT is NSNull) {
            guard let parsed = parseStrictInt(rawT), parsed >= 0 else {
                return errorResult("Invalid t: expected a non-negative integer.")
            }
            t = parsed
        } else {
            t = 0
        }
        let mip = (args["mip"] as? Bool) ?? false
        let scaleBar = (args["scale_bar"] as? Bool) ?? true
        let masks = (args["masks"] as? Bool) ?? false
        let seams = (args["seams"] as? Bool) ?? false
        let clip = (args["clip"] as? Bool) ?? false
        let diffGain: Float
        if let rawGain = args["diff_gain"], !(rawGain is NSNull) {
            guard let g = parseFiniteDouble(rawGain), g > 0, Float(g).isFinite, Float(g) > 0 else {
                return errorResult("Invalid diff_gain: expected a finite positive number.")
            }
            diffGain = Float(g)
        } else {
            diffGain = 3.0
        }
        let returnImage = (args["return_image"] as? Bool) ?? true

        var bundle = try ChannelLoader.load(urls: [url], zIndex: z, tIndex: t, mip: mip)
        if let recPath = args["recipe_path"] as? String, !recPath.isEmpty {
            let recipe = try DisplayRecipe.load(from: URL(fileURLWithPath: (recPath as NSString).expandingTildeInPath))
            bundle = recipe.applied(to: bundle)
        }

        let cropRect: ExportCropRect?
        if let rawCrop = args["crop"], !(rawCrop is NSNull) {
            guard let cropDict = rawCrop as? [String: Any],
                  let parsed = parseRectDict(cropDict),
                  isBoundedFinite(parsed.origin.x),
                  isBoundedFinite(parsed.origin.y),
                  isBoundedFinite(parsed.size.width),
                  isBoundedFinite(parsed.size.height) else {
                return errorResult("Invalid crop rectangle: expected {x, y, width, height} with finite bounded coordinates and positive width and height.")
            }
            cropRect = ExportCropRect(
                x: Int(parsed.origin.x.rounded()),
                y: Int(parsed.origin.y.rounded()),
                width: max(1, Int(parsed.size.width.rounded())),
                height: max(1, Int(parsed.size.height.rounded()))
            ).clamped(toWidth: bundle.width, height: bundle.height)
        } else {
            cropRect = nil
        }

        let outURL: URL
        if let customOut = args["output_png"] as? String, !customOut.isEmpty {
            outURL = URL(fileURLWithPath: (customOut as NSString).expandingTildeInPath)
        } else {
            outURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("fieldglass-mcp-\(UUID().uuidString.prefix(8)).png")
        }

        var warnings: [String] = []

        if mode == "residual" {
            let partnerURL = try resolvePath(args, key: "partner_path")
            let partner = try ChannelLoader.load(urls: [partnerURL], zIndex: z, tIndex: t, mip: mip)
            guard bundle.width == partner.width, bundle.height == partner.height else {
                throw FieldglassError.dimensionMismatch(
                    expectedWidth: bundle.width, expectedHeight: bundle.height,
                    actualWidth: partner.width, actualHeight: partner.height, fileName: partner.title
                )
            }
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if seams {
                warnings.append("Stitch seam overlay is not supported in residual mode and was omitted.")
            }
            if clip {
                warnings.append("Clipping overlay is not supported in residual mode and was omitted.")
            }
            if let cropRect {
                var cfg = ExportConfiguration()
                cfg.layout = .stageDifference
                cfg.format = .png
                cfg.cropRect = cropRect
                cfg.diffGain = diffGain
                cfg.showScaleBar = scaleBar
                cfg.showMasks = masks
                cfg.maxOutputEdge = 2048
                try HeadlessExporter.exportConfigured(bundle: bundle, partner: partner, config: cfg, to: outURL)
            } else if masks {
                var cfg = ExportConfiguration()
                cfg.layout = .stageDifference
                cfg.format = .png
                cfg.diffGain = diffGain
                cfg.showScaleBar = scaleBar
                cfg.showMasks = true
                cfg.maxOutputEdge = 2048
                try HeadlessExporter.exportConfigured(bundle: bundle, partner: partner, config: cfg, to: outURL)
            } else {
                try HeadlessExporter.exportStageDifferencePNG(
                    current: bundle, partner: partner, to: outURL, gain: diffGain, showScaleBar: scaleBar
                )
            }
        } else if mode == "grid" {
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var cfg = ExportConfiguration()
            cfg.layout = .splitGrid
            cfg.format = .png
            cfg.cropRect = cropRect
            cfg.showScaleBar = scaleBar
            cfg.showMasks = masks
            cfg.showStitchSeams = seams
            cfg.showClipOverlay = clip
            if cropRect != nil {
                cfg.maxOutputEdge = 2048
            }
            try HeadlessExporter.exportConfigured(bundle: bundle, config: cfg, to: outURL)
        } else if let cropRect {
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var cfg = ExportConfiguration()
            cfg.layout = .composite
            cfg.format = .png
            cfg.cropRect = cropRect
            cfg.showScaleBar = scaleBar
            cfg.showMasks = masks
            cfg.showStitchSeams = seams
            cfg.showClipOverlay = clip
            cfg.maxOutputEdge = 2048
            try HeadlessExporter.exportConfigured(bundle: bundle, config: cfg, to: outURL)
        } else {
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try HeadlessExporter.exportPNG(
                bundle: bundle, to: outURL, showClipOverlay: clip, showMasks: masks,
                showScaleBar: scaleBar, showStitchSeams: seams
            )
        }

        var metaPayload: [String: Any] = [
            "output_png": outURL.path,
            "mode": mode,
            "source_width": bundle.width,
            "source_height": bundle.height,
            "channels": bundle.channels.map(\.label),
        ]
        if let cropRect {
            metaPayload["crop"] = [
                "x": cropRect.x,
                "y": cropRect.y,
                "width": cropRect.width,
                "height": cropRect.height,
            ]
        }
        if !warnings.isEmpty {
            metaPayload["warnings"] = warnings
        }

        var content: [[String: Any]] = [[
            "type": "text",
            "text": prettyJSON(metaPayload),
        ]]

        if returnImage, let b64 = downscaledPNGBase64(url: outURL, maxEdge: 1024) {
            content.append([
                "type": "image",
                "data": b64,
                "mimeType": "image/png",
            ])
        }
        return ["content": content, "isError": false]
    }

    private static func toolMeasureROIs(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args)
        let bundle = try ChannelLoader.load(urls: [url])
        let partner: ChannelBundle?
        if let rawPartner = args["partner_path"], !(rawPartner is NSNull) {
            let pURL = try resolvePath(args, key: "partner_path")
            partner = try ChannelLoader.load(urls: [pURL])
        } else {
            partner = nil
        }

        let fmt: String
        if let rawFmt = args["format"], !(rawFmt is NSNull) {
            guard let fmtStr = rawFmt as? String else {
                return errorResult("Invalid format: expected one of json, tsv, csv.")
            }
            let normalized = fmtStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["json", "tsv", "csv"].contains(normalized) else {
                return errorResult("Invalid format '\(fmtStr)': expected one of json, tsv, csv.")
            }
            fmt = normalized
        } else {
            fmt = "json"
        }

        var rois: [ImageJROI] = []
        let hasExplicitROIFile = args["roi_file"] != nil && !(args["roi_file"] is NSNull)
        let hasExplicitROIs = args["rois"] != nil && !(args["rois"] is NSNull)

        if hasExplicitROIFile {
            guard let roiFile = args["roi_file"] as? String, !roiFile.isEmpty else {
                return errorResult("Invalid roi_file: expected a non-empty file path string.")
            }
            let loaded = try ImageJROICodec.load(from: URL(fileURLWithPath: (roiFile as NSString).expandingTildeInPath))
            guard !loaded.isEmpty else {
                return errorResult("ROI file '\(roiFile)' contained no valid ROIs.")
            }
            rois.append(contentsOf: loaded)
        }
        if hasExplicitROIs {
            guard let inline = args["rois"] as? [[String: Any]], !inline.isEmpty else {
                return errorResult("Invalid rois: expected a non-empty array of ROI objects.")
            }
            switch parseInlineROIsStrict(inline) {
            case .success(let parsed):
                rois.append(contentsOf: parsed)
            case .failure(let message):
                return errorResult(message)
            }
        }
        if !hasExplicitROIFile && !hasExplicitROIs {
            rois.append(ImageJROI.rectangle(name: "FullImage", rect: CGRect(x: 0, y: 0, width: bundle.width, height: bundle.height)))
        }

        let results = ROIMeasurementEngine.measure(rois: rois, in: bundle, partner: partner)
        if fmt == "tsv" { return textResult(ROIMeasurementEngine.formatTable(results, delimiter: "\t")) }
        if fmt == "csv" { return textResult(ROIMeasurementEngine.formatTable(results, delimiter: ",")) }

        let jsonRows: [[String: Any]] = results.map { r in
            [
                "roi": r.roiName,
                "type": r.roiType.displayName,
                "pixels": r.pixelCount,
                "area_um2": r.areaUm2 as Any,
                "perimeter_px": r.perimeterPx,
                "perimeter_um": r.perimeterUm as Any,
                "centroid": [r.centroidX, r.centroidY],
                "channels": r.channels.map { c in
                    [
                        "channel": c.channelLabel,
                        "isPartner": c.isPartner,
                        "mean": c.mean,
                        "stdDev": c.stdDev,
                        "median": c.median,
                        "min": Int(c.minValue),
                        "max": Int(c.maxValue),
                        "minPhysical": c.minPhysical,
                        "maxPhysical": c.maxPhysical,
                        "intDen": c.intDen,
                        "rawIntDen": c.rawIntDen,
                    ] as [String: Any]
                },
            ]
        }
        return textResult(prettyJSON(["measurements": jsonRows]))
    }

    private static func toolThresholdAndParticles(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args)
        let bundle = try ChannelLoader.load(urls: [url])
        guard !bundle.channels.isEmpty else {
            return errorResult("Image '\(url.lastPathComponent)' has no channels.")
        }

        let chIdx: Int
        if let rawChannel = args["channel"], !(rawChannel is NSNull) {
            guard let parsed = parseStrictInt(rawChannel), parsed >= 0, parsed < bundle.channels.count else {
                return errorResult("Invalid channel index '\(rawChannel)': valid range is 0..<\(bundle.channels.count).")
            }
            chIdx = parsed
        } else {
            chIdx = 0
        }
        let ch = bundle.channels[chIdx]

        let methodStr: String
        if let rawMethod = args["method"], !(rawMethod is NSNull) {
            guard let s = rawMethod as? String else {
                return errorResult("Invalid method: expected one of otsu, triangle, yen, li, moments, manual.")
            }
            methodStr = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        } else {
            methodStr = "otsu"
        }
        let autoMethod: AutoThresholdMethod?
        switch methodStr {
        case "otsu": autoMethod = .otsu
        case "triangle": autoMethod = .triangle
        case "yen": autoMethod = .yen
        case "li": autoMethod = .li
        case "moments": autoMethod = .moments
        case "manual": autoMethod = nil
        default:
            return errorResult("Invalid threshold method '\(methodStr)': expected one of otsu, triangle, yen, li, moments, manual.")
        }

        let minArea: Int
        if let rawMinArea = args["min_area_px"], !(rawMinArea is NSNull) {
            guard let parsed = parseStrictInt(rawMinArea), parsed >= 1 else {
                return errorResult("Invalid min_area_px: expected an integer >= 1.")
            }
            minArea = parsed
        } else {
            minArea = 4
        }

        let roiRect: CGRect?
        if let rawROI = args["roi"], !(rawROI is NSNull) {
            guard let roiDict = rawROI as? [String: Any],
                  let parsed = parseRectDict(roiDict) else {
                return errorResult("Invalid roi: expected {x, y, width, height} with finite bounded coordinates and positive width and height.")
            }
            roiRect = parsed
        } else {
            roiRect = nil
        }

        let thresholdPixels: [UInt16]
        if let roiRect {
            let w = ch.plane.width
            let h = ch.plane.height
            let x0 = max(0, min(w, Int(floor(roiRect.minX))))
            let y0 = max(0, min(h, Int(floor(roiRect.minY))))
            let x1 = max(x0, min(w, Int(ceil(roiRect.maxX))))
            let y1 = max(y0, min(h, Int(ceil(roiRect.maxY))))
            guard x1 > x0 && y1 > y0 else {
                return errorResult("ROI does not intersect image bounds (\(w)×\(h)).")
            }
            var roiPx = [UInt16]()
            roiPx.reserveCapacity((x1 - x0) * (y1 - y0))
            ch.plane.pixels.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for y in y0..<y1 {
                    let rowStart = y * w + x0
                    roiPx.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: rowStart), count: x1 - x0))
                }
            }
            thresholdPixels = roiPx
        } else {
            thresholdPixels = ch.plane.pixels
        }

        let upper: UInt16
        if let rawUpper = args["upper"], !(rawUpper is NSNull) {
            guard let parsed = parseStrictInt(rawUpper) else {
                return errorResult("Invalid upper threshold: expected an integer.")
            }
            upper = UInt16(clamping: parsed)
        } else {
            upper = 65535
        }

        let lower: UInt16
        if let autoMethod {
            lower = ThresholdEngine.autoThreshold(method: autoMethod, pixels: thresholdPixels)
        } else if let rawLower = args["lower"], !(rawLower is NSNull) {
            guard let parsed = parseStrictInt(rawLower) else {
                return errorResult("Invalid lower threshold: expected an integer.")
            }
            lower = UInt16(clamping: parsed)
        } else {
            lower = roiRect != nil
                ? HistogramMath.computeStats(pixels: thresholdPixels).median
                : ch.stats.median
        }

        let summary = ThresholdEngine.analyzeParticles(
            plane: ch.plane,
            lower: lower,
            upper: upper,
            minAreaPx: minArea,
            roi: roiRect,
            physicalSizeXUm: bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil,
            pixelSizeYUm: bundle.hasValidCalibration ? bundle.effectivePhysicalSizeYUm : nil
        )

        var exportedZip: String? = nil
        var exportedParticleCount: Int? = nil
        var exportTruncated: Bool? = nil
        if let zipPath = args["export_roiset_zip"] as? String, !zipPath.isEmpty {
            if !summary.particles.isEmpty {
                let dest = URL(fileURLWithPath: (zipPath as NSString).expandingTildeInPath)
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                let pROIs = summary.particles.prefix(1000).map { p in
                    ImageJROI.rectangle(name: String(format: "Particle-%04d", p.id), rect: p.bounds, colorARGB: 0xFF22D3EE)
                }
                try ImageJROICodec.save(pROIs, to: dest)
                exportedZip = dest.path
                exportedParticleCount = pROIs.count
                exportTruncated = summary.particleCount > pROIs.count
            } else {
                exportedParticleCount = 0
                exportTruncated = false
            }
        }

        let cal = ch.plane.intensityCalibration
        var payload: [String: Any] = [
            "channel": ch.label,
            "method": methodStr,
            "lowerThreshold": Int(summary.lowerThreshold),
            "upperThreshold": Int(summary.upperThreshold),
            "lowerThresholdPhysical": cal.physicalValue(forUInt16: summary.lowerThreshold),
            "upperThresholdPhysical": cal.physicalValue(forUInt16: summary.upperThreshold),
            "foregroundPixels": summary.foregroundPixels,
            "totalPixels": summary.totalPixels,
            "areaFractionPercent": summary.areaFractionPercent,
            "particleCount": summary.particleCount,
            "meanParticleAreaPx": summary.meanParticleAreaPx,
            "meanParticleAreaUm2": summary.meanParticleAreaUm2 as Any,
            "topParticles": summary.particles.prefix(50).map { p in
                let maxPhys = cal.physicalValue(forUInt16: p.maxIntensity)
                return [
                    "id": p.id, "pixels": p.pixelCount, "area_um2": p.areaUm2 as Any,
                    "centroid": [p.centroid.x, p.centroid.y],
                    "bounds": [p.bounds.minX, p.bounds.minY, p.bounds.width, p.bounds.height],
                    "mean": p.meanIntensity,
                    "max": maxPhys,
                    "maxIntensity": maxPhys,
                    "maxRaw": Int(p.maxIntensity),
                ] as [String: Any]
            },
        ]
        if let exportedZip { payload["exportedRoiSetZip"] = exportedZip }
        if let exportedParticleCount { payload["exportedParticleCount"] = exportedParticleCount }
        if let exportTruncated { payload["truncated"] = exportTruncated }
        return textResult(prettyJSON(payload))
    }

    private static func toolColocalization(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args)
        let bundle = try ChannelLoader.load(urls: [url])
        guard !bundle.channels.isEmpty else {
            return errorResult("Image '\(url.lastPathComponent)' has no channels.")
        }

        let chAIdx: Int
        if let rawA = args["channel_a"], !(rawA is NSNull) {
            guard let parsed = parseStrictInt(rawA), parsed >= 0, parsed < bundle.channels.count else {
                return errorResult("Invalid channel_a '\(rawA)': valid range is 0..<\(bundle.channels.count).")
            }
            chAIdx = parsed
        } else {
            chAIdx = 0
        }
        let chA = bundle.channels[chAIdx]

        let planeB: TIFFPlane
        let labelB: String
        if let rawPartner = args["partner_path"], !(rawPartner is NSNull) {
            let pURL = try resolvePath(args, key: "partner_path")
            let partner = try ChannelLoader.load(urls: [pURL])
            guard !partner.channels.isEmpty else {
                return errorResult("Partner image '\(pURL.lastPathComponent)' has no channels.")
            }
            let bIdx: Int
            if let rawB = args["channel_b"], !(rawB is NSNull) {
                guard let parsed = parseStrictInt(rawB), parsed >= 0, parsed < partner.channels.count else {
                    return errorResult("Invalid channel_b '\(rawB)' for partner image: valid range is 0..<\(partner.channels.count).")
                }
                bIdx = parsed
            } else {
                bIdx = 0
            }
            planeB = partner.channels[bIdx].plane
            labelB = "Partner: \(partner.channels[bIdx].label)"
        } else {
            let bIdx: Int
            if let rawB = args["channel_b"], !(rawB is NSNull) {
                guard let parsed = parseStrictInt(rawB), parsed >= 0, parsed < bundle.channels.count else {
                    return errorResult("Invalid channel_b '\(rawB)': valid range is 0..<\(bundle.channels.count).")
                }
                bIdx = parsed
            } else {
                bIdx = bundle.channels.count > 1 ? 1 : 0
            }
            planeB = bundle.channels[bIdx].plane
            labelB = bundle.channels[bIdx].label
        }

        let roi: ImageJROI?
        if let rawROI = args["roi"], !(rawROI is NSNull) {
            guard let roiDict = rawROI as? [String: Any],
                  let parsed = parseRectDict(roiDict) else {
                return errorResult("Invalid roi: expected {x, y, width, height} with finite bounded coordinates and positive width and height.")
            }
            roi = ImageJROI.rectangle(name: "ScopeROI", rect: parsed)
        } else {
            roi = nil
        }

        guard let res = ColocalizationEngine.analyze(
            planeA: chA.plane, labelA: chA.label, planeB: planeB, labelB: labelB, roi: roi
        ) else {
            return errorResult("Colocalization failed: planes must have identical pixel dimensions and ROI must overlap >= 2 pixels.")
        }
        let interp: String = res.pearsonR >= 0.70 ? "strong_positive"
            : (res.pearsonR >= 0.35 ? "moderate_positive"
            : (res.pearsonR >= -0.15 ? "weak_or_independent" : "segregated_negative"))
        return textResult(prettyJSON([
            "channelA": res.channelALabel,
            "channelB": res.channelBLabel,
            "pixelCount": res.pixelCount,
            "pearsonR": res.pearsonR,
            "pearsonAboveThreshold": res.pearsonAboveThreshold,
            "mandersM1": res.mandersM1,
            "mandersM2": res.mandersM2,
            "liICQ": res.liICQ,
            "costesThresholdA": Int(res.thresholdA),
            "costesThresholdB": Int(res.thresholdB),
            "thresholdAPhysical": res.thresholdAPhysical,
            "thresholdBPhysical": res.thresholdBPhysical,
            "thresholdMethod": res.thresholdMethodUsed,
            "regressionSlope": res.regressionSlope,
            "regressionIntercept": res.regressionIntercept,
            "interpretation": interp,
        ]))
    }

    private static func toolInspectStitchSeams(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args)
        let bundle = try ChannelLoader.load(urls: [url])
        guard let ov = bundle.stitchOverlay else {
            return textResult(prettyJSON(["hasStitchMetadata": false, "message": "No stitching_metadata.json found for \(url.lastPathComponent)"]))
        }
        let worst = ov.seams.sorted { $0.residualPx > $1.residualPx }.prefix(10)
        return textResult(prettyJSON([
            "hasStitchMetadata": true,
            "tileCount": ov.tiles.count,
            "seamCount": ov.seams.count,
            "meanResidualPx": ov.meanResidualPx,
            "maxResidualPx": ov.maxResidualPx,
            "worstSeams": worst.map { s in
                [
                    "id": s.id,
                    "tileA": s.tileA, "tileB": s.tileB,
                    "residualPx": s.residualPx,
                    "confidence": s.confidence,
                    "shiftPx": [s.offsetX, s.offsetY],
                ] as [String: Any]
            },
        ]))
    }

    private static func formatSpotiflowSummary(_ ds: SpotiflowDataset, runCount: Int, threshold: Double?) -> [String: Any] {
        let thr = threshold ?? ds.defaultThreshold
        let passing = ds.spots.filter { $0.probability >= thr }
        var byCh: [String: Int] = [:]
        for sp in passing { byCh[sp.channelLabel, default: 0] += 1 }
        return textResult(prettyJSON([
            "hasSpotiflow": true,
            "modelName": ds.modelName ?? "default",
            "totalSpots": ds.spots.count,
            "skippedRowCount": ds.skippedRowCount,
            "threshold": thr,
            "passingSpots": passing.count,
            "channels": ds.channels.map { ch -> [String: Any] in
                [
                    "id": ch.id,
                    "label": ch.label,
                    "wavelengthNm": ch.wavelengthNm.map { $0 as Any } ?? NSNull(),
                    "totalSpots": ch.totalSpots,
                    "medianProbability": ch.medianProbability.isFinite ? ch.medianProbability : 0.0,
                    "spotsInCells": ch.spotsInCells,
                    "spotsOutsideCells": ch.spotsOutsideCells,
                    "skippedRowCount": ch.skippedRowCount,
                ]
            },
            "passingByChannel": byCh,
            "runCount": runCount,
        ]))
    }

    private static func directSpotCSVs(in directory: URL) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.filter { item in
            let name = item.lastPathComponent.lowercased()
            guard name.hasSuffix(".csv"), !name.hasPrefix("._") else { return false }
            guard (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
            guard !name.hasPrefix("summary_"),
                  !name.contains("mask_stats"),
                  !name.contains("combined_stats"),
                  !name.contains("landmarks"),
                  !name.contains("bigwarp") else { return false }
            return true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func toolInspectSpotiflow(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args)
        let threshold: Double?
        if let rawThr = args["threshold"], !(rawThr is NSNull) {
            guard let parsed = parseFiniteDouble(rawThr), parsed >= 0.0, parsed <= 1.0 else {
                return errorResult("Invalid threshold: expected a finite number in [0, 1].")
            }
            threshold = parsed
        } else {
            threshold = nil
        }
        let unboundExtent = 1_000_000_000

        // Explicit spot CSV path: load directly via SpotiflowReader without invoking ChannelLoader on the CSV.
        if url.pathExtension.lowercased() == "csv" {
            guard let ds = SpotiflowReader.load(
                csvURLs: [url],
                sourceDirectory: url.deletingLastPathComponent(),
                channels: [],
                maskPlane: nil,
                width: unboundExtent,
                height: unboundExtent
            ) else {
                return textResult(prettyJSON([
                    "hasSpotiflow": false,
                    "message": "No valid spot detections parsed from \(url.lastPathComponent)",
                ]))
            }
            return formatSpotiflowSummary(ds, runCount: 1, threshold: threshold)
        }

        // Directory: try loading as an image/DIPS folder first; if no images or no discovered runs, inspect spot CSVs directly.
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            if let bundle = try? ChannelLoader.load(urls: [url]), let ds = bundle.spotiflow {
                return formatSpotiflowSummary(ds, runCount: max(1, bundle.spotiflowRuns.count), threshold: threshold)
            }
            let csvs = directSpotCSVs(in: url)
            if !csvs.isEmpty,
               let ds = SpotiflowReader.load(
                   csvURLs: csvs,
                   sourceDirectory: url,
                   channels: [],
                   maskPlane: nil,
                   width: unboundExtent,
                   height: unboundExtent
               ) {
                return formatSpotiflowSummary(ds, runCount: 1, threshold: threshold)
            }
            return textResult(prettyJSON([
                "hasSpotiflow": false,
                "message": "No Spotiflow _spots CSV found in \(url.lastPathComponent)",
            ]))
        }

        let bundle = try ChannelLoader.load(urls: [url])
        guard let ds = bundle.spotiflow else {
            return textResult(prettyJSON(["hasSpotiflow": false, "message": "No Spotiflow _spots CSV found for \(url.lastPathComponent)"]))
        }
        return formatSpotiflowSummary(ds, runCount: max(1, bundle.spotiflowRuns.count), threshold: threshold)
    }

    private static func toolInspectSpatialBundle(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args, key: "bundle_path")
        let sp = try SpatialCompanionLoader.loadBundle(at: url)
        var out: [String: Any] = [
            "bundlePath": sp.bundleURL.path,
            "studyName": sp.manifest.studyName,
            "widthPx": sp.manifest.widthPx,
            "heightPx": sp.manifest.heightPx,
            "pixelSizeUm": sp.manifest.pixelSizeUm,
            "primaryLabel": sp.manifest.primaryLabel ?? "Primary",
            "partnerLabel": sp.manifest.partnerLabel ?? "Partner",
            "partnerChannels": sp.manifest.partnerChannels ?? [],
            "transcriptCount": sp.points?.pointCount ?? 0,
            "geneCount": sp.genes.count,
            "bigWarpLandmarkCount": sp.bigWarpLandmarks.count,
            "adjudicationCount": sp.adjudications.count,
            "priorityROIs": sp.priorityROIs.prefix(15).map { r in
                [
                    "id": r.id, "rank": r.rank, "reason": r.reason,
                    "uScore": r.uScore, "ambiguity": r.ambiguity as Any,
                    "centerPx": [r.centerPx.x, r.centerPx.y],
                ] as [String: Any]
            },
        ]
        if let reg = sp.registration {
            out["registration"] = [
                "method": reg.effectiveMethod as Any,
                "medianErrorUm": reg.medianErrorUm as Any,
                "p95ErrorUm": reg.p95ErrorUm as Any,
                "detectedRotationDeg": reg.detectedRotationDeg as Any,
                "zOffsetUm": reg.zAlignment?.zOffsetUm as Any,
            ]
        }
        if let md = sp.maskDiff {
            out["maskDiff"] = [
                "matched1to1": md.matched1to1, "splits": md.splitCount, "merges": md.mergeCount,
                "missing": md.missingCount, "novel": md.novelCount,
                "reassignedTranscriptFraction": md.reassignedFraction,
                "topFragileCells": md.topFragileCells.prefix(10).map { c in
                    ["cellId": c.cellId, "meanStability": c.meanStability, "reassignedFraction": c.reassignedFraction, "matchClass": c.matchClass] as [String: Any]
                },
                "topGeneDeltas": md.perGeneDeltas.prefix(10).map { g in
                    ["gene": g.gene, "reassignedCount": g.reassignedCount, "reassignedFraction": g.reassignedFraction] as [String: Any]
                },
            ]
        }
        return textResult(prettyJSON(out))
    }

    private static func toolRecordAdjudication(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args, key: "bundle_path")
        let sp = try SpatialCompanionLoader.loadBundle(at: url)
        guard let rawCellA = args["cell_id_a"], !(rawCellA is NSNull),
              let verdictRaw = args["verdict"] as? String else {
            return errorResult("Missing required cell_id_a or verdict")
        }
        guard let cellA = parseStrictInt(rawCellA), cellA >= 0, let cellAU32 = UInt32(exactly: cellA) else {
            return errorResult("Invalid cell_id_a: must be a non-negative 32-bit integer (got \(rawCellA)).")
        }
        let cellBU32: UInt32?
        if let rawCellB = args["cell_id_b"], !(rawCellB is NSNull) {
            guard let cellBInt = parseStrictInt(rawCellB), cellBInt >= 0, let parsedB = UInt32(exactly: cellBInt) else {
                return errorResult("Invalid cell_id_b: must be a non-negative 32-bit integer (got \(rawCellB)).")
            }
            cellBU32 = parsedB
        } else {
            cellBU32 = nil
        }
        let normalizedVerdict = verdictRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let verdict: SpatialAdjudicationVerdict
        if let canonical = SpatialAdjudicationVerdict(rawValue: normalizedVerdict) {
            verdict = canonical
        } else {
            switch normalizedVerdict {
            case "genuine": verdict = .genuineCoexpression
            case "overlap": verdict = .verticalOverlap
            case "merge": verdict = .segMerge
            case "expand": verdict = .segExpansion
            case "reg_err": verdict = .regError
            default:
                let allowed = (SpatialAdjudicationVerdict.allCases.map(\.rawValue) + ["genuine", "overlap", "merge", "expand", "reg_err"]).joined(separator: ", ")
                return errorResult("Unrecognized verdict '\(verdictRaw)'. Expected one of: \(allowed).")
            }
        }
        let note = (args["note"] as? String) ?? "Recorded via Fieldglass MCP"
        let rec = SpatialAdjudicationRecord(
            cellIdA: cellAU32, cellIdB: cellBU32, verdict: verdict, note: note
        )
        try SpatialCompanionLoader.appendAdjudication(rec, to: sp.adjudicationsURL)
        var payload: [String: Any] = [
            "saved": true, "adjudicationsFile": sp.adjudicationsURL.path,
            "cellIdA": Int(cellAU32), "verdict": verdict.rawValue, "totalAdjudications": sp.adjudications.count + 1,
        ]
        if let cellBU32 {
            payload["cellIdB"] = Int(cellBU32)
        }
        return textResult(prettyJSON(payload))
    }

    private static func toolCreateImageJROIs(_ args: [String: Any]) throws -> [String: Any] {
        guard let outPath = args["output_path"] as? String, !outPath.isEmpty,
              let rawROIs = args["rois"] as? [[String: Any]], !rawROIs.isEmpty else {
            return errorResult("Provide output_path and non-empty rois array.")
        }
        let rois: [ImageJROI]
        switch parseInlineROIsStrict(rawROIs) {
        case .success(let parsed):
            rois = parsed
        case .failure(let message):
            return errorResult(message)
        }
        guard !rois.isEmpty else { return errorResult("No valid ROI definitions parsed.") }
        let dest = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
        if dest.pathExtension.lowercased() == "roi" && rois.count > 1 {
            return errorResult("Cannot write \(rois.count) ROIs to a single .roi file ('\(dest.lastPathComponent)'). Use a .zip archive path (e.g. RoiSet.zip) for multiple ROIs.")
        }
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ImageJROICodec.save(rois, to: dest)
        return textResult(prettyJSON(["saved": true, "path": dest.path, "count": rois.count]))
    }

    internal static func quickViewDeepLinkURL(for url: URL) -> URL? {
        var comps = URLComponents()
        comps.scheme = "fieldglass"
        comps.host = "quickview"
        comps.queryItems = [URLQueryItem(name: "path", value: url.standardizedFileURL.path)]
        return comps.url
    }

    private static func toolOpenInFieldglass(_ args: [String: Any]) throws -> [String: Any] {
        let url = try resolvePath(args)
        let requestedQuickView = (args["quickview"] as? Bool) ?? false

        func runOpen(arguments: [String]) -> Int32 {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = arguments
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus
            } catch {
                return -1
            }
        }

        if requestedQuickView {
            if let qvURL = quickViewDeepLinkURL(for: url),
               runOpen(arguments: [qvURL.absoluteString]) == 0 {
                return textResult(prettyJSON([
                    "opened": true,
                    "path": url.path,
                    "quickview": true,
                    "url": qvURL.absoluteString,
                ]))
            }
            let fallbackStatus = runOpen(arguments: ["-a", "Fieldglass", url.path])
            guard fallbackStatus == 0 else {
                return errorResult("Failed to open \(url.lastPathComponent) in Fieldglass (QuickView URL and main app launch both failed).")
            }
            return textResult(prettyJSON([
                "opened": true,
                "path": url.path,
                "quickview": false,
                "note": "QuickView URL launch unavailable; opened in main Fieldglass darkroom instead.",
            ]))
        }

        let status = runOpen(arguments: ["-a", "Fieldglass", url.path])
        guard status == 0 else {
            return errorResult("Failed to open \(url.lastPathComponent) in Fieldglass (exit code \(status)).")
        }
        return textResult(prettyJSON(["opened": true, "path": url.path, "quickview": false]))
    }

    // MARK: - Helpers

    private static let maxCoordinateMagnitude: Double = 1_000_000_000

    private static func isBoundedFinite(_ v: Double) -> Bool {
        v.isFinite && abs(v) <= maxCoordinateMagnitude
    }

    private static func parseFiniteDouble(_ value: Any) -> Double? {
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }
        if let d = value as? Double { return d.isFinite ? d : nil }
        if let i = value as? Int { return Double(i) }
        return nil
    }

    private static func parseStrictInt(_ value: Any) -> Int? {
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            let objType = num.objCType.pointee
            // 'f' (0x66) = Float, 'd' (0x64) = Double, 'Q' (0x51) = UInt64
            if objType == 0x66 || objType == 0x64 {
                return Int(exactly: num.doubleValue)
            }
            if objType == 0x51 {
                return Int(exactly: num.uint64Value)
            }
            return Int(exactly: num.int64Value)
        }
        if let i = value as? Int { return i }
        return nil
    }

    private static func parseRectDict(_ d: [String: Any]) -> CGRect? {
        func num(_ k: String) -> Double? {
            guard let raw = d[k], let v = parseFiniteDouble(raw), isBoundedFinite(v) else { return nil }
            return v
        }
        guard let x = num("x"), let y = num("y"), let w = num("width"), let h = num("height"), w > 0, h > 0 else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private enum StrictROIParseOutcome {
        case success([ImageJROI])
        case failure(String)
    }

    private static func parsePointsStrict(_ rawValue: Any) -> [CGPoint]? {
        guard let rawPoints = rawValue as? [Any] else { return nil }
        var out: [CGPoint] = []
        out.reserveCapacity(rawPoints.count)
        for item in rawPoints {
            guard let pair = item as? [Any], pair.count >= 2,
                  let x = parseFiniteDouble(pair[0]),
                  let y = parseFiniteDouble(pair[1]),
                  isBoundedFinite(x), isBoundedFinite(y) else {
                return nil
            }
            out.append(CGPoint(x: x, y: y))
        }
        return out
    }

    private static func parseInlineROIsStrict(_ raw: [[String: Any]]) -> StrictROIParseOutcome {
        var out: [ImageJROI] = []
        out.reserveCapacity(raw.count)
        for (i, d) in raw.enumerated() {
            let name = (d["name"] as? String) ?? String(format: "ROI-%03d", i + 1)
            let kind: String
            if let rawType = d["type"], !(rawType is NSNull) {
                guard let typeStr = rawType as? String else {
                    return .failure("Invalid ROI #\(i + 1) ('\(name)'): 'type' must be a string.")
                }
                kind = typeStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } else {
                kind = "rect"
            }

            let customColor: UInt32?
            if let rawColor = d["color_hex"], !(rawColor is NSNull) {
                guard let hexStr = rawColor as? String,
                      let parsedColor = ColorHexParser.parseARGB(hexStr) else {
                    return .failure("Invalid ROI #\(i + 1) ('\(name)'): invalid color_hex '\(rawColor)'.")
                }
                customColor = parsedColor
            } else {
                customColor = nil
            }

            func resolveRect() -> CGRect? {
                if let rawBounds = d["bounds"], !(rawBounds is NSNull) {
                    guard let boundsDict = rawBounds as? [String: Any] else { return nil }
                    return parseRectDict(boundsDict)
                }
                return parseRectDict(d)
            }

            switch kind {
            case "rect", "rectangle":
                guard let r = resolveRect() else {
                    return .failure("Invalid ROI #\(i + 1) ('\(name)'): rect requires finite bounded {x, y, width, height} with positive width and height.")
                }
                out.append(ImageJROI.rectangle(name: name, rect: r, colorARGB: customColor ?? 0xFF34D399))

            case "oval", "ellipse":
                guard let r = resolveRect() else {
                    return .failure("Invalid ROI #\(i + 1) ('\(name)'): oval requires finite bounded {x, y, width, height} with positive width and height.")
                }
                out.append(ImageJROI.oval(name: name, rect: r, colorARGB: customColor ?? 0xFF38BDF8))

            case "polygon", "poly":
                guard let rawPts = d["points"], let pts = parsePointsStrict(rawPts), pts.count >= 3 else {
                    return .failure("Invalid ROI #\(i + 1) ('\(name)'): polygon requires at least 3 finite bounded [x, y] points.")
                }
                out.append(ImageJROI.polygon(name: name, points: pts, closed: true, colorARGB: customColor ?? 0xFFF472B6))

            case "line":
                guard let rawPts = d["points"], let pts = parsePointsStrict(rawPts), pts.count >= 2 else {
                    return .failure("Invalid ROI #\(i + 1) ('\(name)'): line requires at least 2 finite bounded [x, y] points.")
                }
                out.append(ImageJROI.line(name: name, start: pts[0], end: pts[1], colorARGB: customColor ?? 0xFFFACC15))

            case "point", "multipoint", "points":
                guard let rawPts = d["points"], let pts = parsePointsStrict(rawPts), !pts.isEmpty else {
                    return .failure("Invalid ROI #\(i + 1) ('\(name)'): point ROI requires at least 1 finite bounded [x, y] point.")
                }
                out.append(ImageJROI.multiPoint(name: name, points: pts, colorARGB: customColor ?? 0xFFFACC15))

            default:
                return .failure("Invalid ROI #\(i + 1) ('\(name)'): unsupported ROI type '\(kind)'. Expected one of: rect, oval, polygon, line, point.")
            }
        }
        return .success(out)
    }

    internal static func parseInlineROIs(_ raw: [[String: Any]]) -> [ImageJROI] {
        var out: [ImageJROI] = []
        for (i, d) in raw.enumerated() {
            let name = (d["name"] as? String) ?? String(format: "ROI-%03d", i + 1)
            let kind = ((d["type"] as? String) ?? "rect").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let customColor = (d["color_hex"] as? String).flatMap(ColorHexParser.parseARGB)
            let pts: [CGPoint] = ((d["points"] as? [[Any]]) ?? []).compactMap { pair in
                guard pair.count >= 2,
                      let x = parseFiniteDouble(pair[0]),
                      let y = parseFiniteDouble(pair[1]),
                      isBoundedFinite(x), isBoundedFinite(y) else { return nil }
                return CGPoint(x: x, y: y)
            }
            let rect = (d["bounds"] as? [String: Any]).flatMap(parseRectDict) ?? parseRectDict(d)
            switch kind {
            case "rect", "rectangle":
                if let r = rect {
                    out.append(ImageJROI.rectangle(name: name, rect: r, colorARGB: customColor ?? 0xFF34D399))
                }
            case "oval", "ellipse":
                if let r = rect {
                    out.append(ImageJROI.oval(name: name, rect: r, colorARGB: customColor ?? 0xFF38BDF8))
                }
            case "polygon", "poly":
                if pts.count >= 3 {
                    out.append(ImageJROI.polygon(name: name, points: pts, closed: true, colorARGB: customColor ?? 0xFFF472B6))
                }
            case "line":
                if pts.count >= 2 {
                    out.append(ImageJROI.line(name: name, start: pts[0], end: pts[1], colorARGB: customColor ?? 0xFFFACC15))
                }
            case "point", "multipoint", "points":
                if !pts.isEmpty {
                    out.append(ImageJROI.multiPoint(name: name, points: pts, colorARGB: customColor ?? 0xFFFACC15))
                }
            default:
                break
            }
        }
        return out
    }

    private static func downscaledPNGBase64(url: URL, maxEdge: Int) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, thumb, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (mutable as Data).base64EncodedString()
    }

    private static func textResult(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": false]
    }

    private static func errorResult(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": "Error: \(message)"]], "isError": true]
    }

    private static func okResponse(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static func encodeJSON(_ obj: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: obj, options: [])
    }

    private static func prettyJSON(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
