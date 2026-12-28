import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Pre-Stitch Raw Imaris (.ims) Multi-Tile Stage Grid Visualizer

struct IMSTileGridView: View {
    let model: AppModel
    let urls: [URL]

    enum DisplayMode: String, CaseIterable {
        case stageMosaic = "Stage Mosaic"
        case tileCards = "Tile Grid"
    }

    @ViewState private var grid: IMSTileGrid?
    @ViewState private var isLoading = true
    @ViewState private var loadError: String?
    @ViewState private var useMIP = false
    @ViewState private var displayMode: DisplayMode = .stageMosaic
    @ViewState private var showBorders = true
    @ViewState private var visibleChannels: [Bool] = []
    @ViewState private var mosaicImage: NSImage?
    @ViewState private var tileImages: [Int: NSImage] = [:]
    @ViewState private var hoveredTileID: Int?
    @ViewState private var loadElapsedMs: Double?
    @ViewState private var loadToken = 0
    @ViewState private var renderToken = 0
    @ViewState private var renderTask: Task<Void, Never>? = nil

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text(verbatim: "Reading \(urls.count) raw .ims pyramid headers & stage coordinates…")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                    Button("Cancel") {
                        loadToken += 1
                        isLoading = false
                        loadError = "Cancelled loading raw .ims tile grid."
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .padding(.top, 2)
                    .help("Cancel loading raw .ims tile headers")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = loadError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundStyle(WorkbenchPalette.amber)
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(Darkroom.secondary)
                    Button("Retry") {
                        loadGrid(mip: useMIP)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let grid {
                toolbar(grid)
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                if displayMode == .stageMosaic {
                    stageMosaicPane(grid)
                } else {
                    tileCardsPane(grid)
                }
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                footerBar(grid)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear { loadGrid(mip: false) }
        .onDisappear {
            renderTask?.cancel()
            renderTask = nil
            renderToken += 1
            loadToken += 1
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.grid.3x3.topleft.filled")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                Text("Raw Imaris (.ims) Pre-Stitch Tile Grid")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                if let grid {
                    Text(verbatim: String(
                        format: "%@ · %d×%d stage grid (%d tiles · %.2f GB raw) · %.1f%% stage overlap%@",
                        grid.experimentName, grid.gridCols, grid.gridRows, grid.tiles.count, grid.totalSizeGB,
                        grid.estimatedOverlapPercent,
                        loadElapsedMs.map { String(format: " · loaded in %.0f ms", $0) } ?? ""
                    ))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
            }
            .frame(minWidth: 0, alignment: .leading)
            Spacer(minLength: 6)
            Button {
                model.openRunner(.process)
            } label: {
                Label("Process Tiles…", systemImage: "play.rectangle")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .help("Open Pipeline Runner to process raw .ims tiles into TIFF")
            WorkbenchWindowTrailingControls(model: model, kind: .imsTileGrid, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func toolbar(_ grid: IMSTileGrid) -> some View {
        HStack(spacing: 10) {
            DarkroomSegmentedSwitch(
                options: DisplayMode.allCases.map { (value: $0, title: $0.rawValue) },
                selection: $displayMode,
                compact: true,
                helpText: "Switch between Stage Mosaic layout and Tile Grid cards"
            )
            .fixedSize()

            Divider().frame(height: 16).overlay(Darkroom.hairline)

            // Per-channel visibility toggles (horizontally scrollable for ≥6-channel .ims files)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Array(grid.channelLabels.enumerated()), id: \.offset) { idx, label in
                        let on = idx < visibleChannels.count ? visibleChannels[idx] : true
                        let tint = idx < grid.channelTints.count ? grid.channelTints[idx].color : .white
                        Button {
                            guard idx < visibleChannels.count else { return }
                            visibleChannels[idx].toggle()
                            rerender(grid)
                        } label: {
                            HStack(spacing: 4) {
                                Circle().fill(tint).frame(width: 7, height: 7).opacity(on ? 1 : 0.25)
                                Text(verbatim: label)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: on))
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            DarkroomSegmentedSwitch(
                options: [(false, "Mid-Z"), (true, "MIP")],
                selection: useMIP,
                helpText: "Switch between Mid-Z slice and fast pyramid Max Intensity Projection across all Z slices"
            ) { next in
                guard next != useMIP else { return }
                useMIP = next
                loadGrid(mip: next)
            }

            if displayMode == .stageMosaic {
                DarkroomEyeToggle(
                    isVisible: showBorders,
                    label: "Borders",
                    bordered: true,
                    helpText: showBorders ? "Tile borders visible — click to hide" : "Tile borders hidden — click to show"
                ) {
                    showBorders.toggle()
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Darkroom.sidebar.opacity(0.75))
    }

    private func stageMosaicPane(_ grid: IMSTileGrid) -> some View {
        GeometryReader { geo in
            ZStack {
                Darkroom.canvas
                if let img = mosaicImage {
                    let imgAspect = max(0.01, img.size.width / max(1, img.size.height))
                    let pad: CGFloat = 24
                    let maxW = max(1, geo.size.width - pad * 2)
                    let maxH = max(1, geo.size.height - pad * 2)
                    let drawW = (maxW / maxH > imgAspect) ? maxH * imgAspect : maxW
                    let drawH = drawW / imgAspect

                    ZStack(alignment: .topLeading) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: drawW, height: drawH)

                        // Interactive tile overlays (exact stage coordinates when available, else uniform grid fallback!)
                        let minX = grid.tiles.compactMap(\.extMinXUm).min() ?? 0
                        let maxX = grid.tiles.compactMap(\.extMaxXUm).max() ?? 1
                        let minY = grid.tiles.compactMap(\.extMinYUm).min() ?? 0
                        let maxY = grid.tiles.compactMap(\.extMaxYUm).max() ?? 1
                        let spanX = max(1e-6, maxX - minX)
                        let spanY = max(1e-6, maxY - minY)
                        let gCols = max(1, grid.gridCols)
                        let gRows = max(1, grid.gridRows)
                        let fallbackStep = max(0.5, 1.0 - grid.estimatedOverlapPercent / 100.0)
                        let fallbackSpanX = Double(max(0, gCols - 1)) * fallbackStep + 1.0
                        let fallbackSpanY = Double(max(0, gRows - 1)) * fallbackStep + 1.0

                        ForEach(grid.tiles) { tile in
                            let rect: CGRect = {
                                if grid.hasStageCoordinates,
                                   let tx0 = tile.extMinXUm, let tx1 = tile.extMaxXUm,
                                   let ty0 = tile.extMinYUm, let ty1 = tile.extMaxYUm {
                                    return CGRect(
                                        x: (tx0 - minX) / spanX * drawW,
                                        y: (ty0 - minY) / spanY * drawH,
                                        width: (tx1 - tx0) / spanX * drawW,
                                        height: (ty1 - ty0) / spanY * drawH
                                    )
                                }
                                return CGRect(
                                    x: CGFloat(Double(tile.gridCol) * fallbackStep / fallbackSpanX) * drawW,
                                    y: CGFloat(Double(tile.gridRow) * fallbackStep / fallbackSpanY) * drawH,
                                    width: CGFloat(1.0 / fallbackSpanX) * drawW,
                                    height: CGFloat(1.0 / fallbackSpanY) * drawH
                                )
                            }()
                            let isHover = hoveredTileID == tile.id
                            Button { openTile(tile) } label: {
                                ZStack(alignment: .topLeading) {
                                    Rectangle()
                                        .fill(isHover ? WorkbenchPalette.emerald.opacity(0.10) : Color.clear)
                                        .overlay(
                                            Rectangle().strokeBorder(
                                                isHover ? WorkbenchPalette.emerald : (showBorders ? Color.white.opacity(0.32) : Color.clear),
                                                style: StrokeStyle(lineWidth: isHover ? 2 : 1, dash: isHover ? [] : [4, 3])
                                            )
                                        )
                                    if showBorders || isHover {
                                        HStack(spacing: 4) {
                                            Text(verbatim: "F\(tile.id)")
                                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                                .foregroundStyle(isHover ? Color.black : Darkroom.text)
                                            Text(verbatim: "\(tile.sizeZ)Z")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(isHover ? Color.black.opacity(0.75) : Darkroom.secondary)
                                        }
                                        .padding(.horizontal, 6).padding(.vertical, 2.5)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(isHover ? WorkbenchPalette.emerald : Color.black.opacity(0.68)))
                                        .padding(6)
                                    }
                                }
                                .frame(width: rect.width, height: rect.height)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .offset(x: rect.minX, y: rect.minY)
                            .onHover { inside in hoveredTileID = inside ? tile.id : (hoveredTileID == tile.id ? nil : hoveredTileID) }
                            .help("Click to open full-resolution 3D stack \(tile.fileName) (\(tile.widthPx)×\(tile.heightPx)×\(tile.sizeZ) Z)")
                        }
                    }
                    .frame(width: drawW, height: drawH)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                    .shadow(color: .black.opacity(0.5), radius: 14, y: 4)
                } else {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text("Rendering stage mosaic preview…")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                    }
                }
            }
        }
    }

    private func tileCardsPane(_ grid: IMSTileGrid) -> some View {
        GeometryReader { geo in
            let cols = max(1, grid.gridCols)
            let minColW: CGFloat = 140
            let spacing: CGFloat = 10
            let pad: CGFloat = 14
            let contentMinW = max(
                geo.size.width - pad * 2,
                CGFloat(cols) * minColW + CGFloat(max(0, cols - 1)) * spacing
            )
            ScrollView([.horizontal, .vertical]) {
                let sorted = grid.tiles.sorted {
                    if $0.gridRow != $1.gridRow { return $0.gridRow < $1.gridRow }
                    return $0.gridCol < $1.gridCol
                }
                let columns = Array(repeating: GridItem(.flexible(minimum: minColW), spacing: spacing), count: cols)
                LazyVGrid(columns: columns, spacing: spacing) {
                    ForEach(sorted) { tile in
                        Button { openTile(tile) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack(alignment: .topLeading) {
                                    if let img = tileImages[tile.id] {
                                        Image(nsImage: img)
                                            .resizable()
                                            .aspectRatio(1, contentMode: .fit)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                    } else {
                                        RoundedRectangle(cornerRadius: 6).fill(Darkroom.card).aspectRatio(1, contentMode: .fit)
                                    }
                                    Text(verbatim: "F\(tile.id) · r\(tile.gridRow)c\(tile.gridCol)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(Darkroom.text)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(Color.black.opacity(0.72)))
                                        .padding(6)
                                }
                                HStack {
                                    Text(verbatim: "\(tile.widthPx)×\(tile.heightPx) · \(tile.sizeZ)Z")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(verbatim: String(format: "%.0f MB", Double(tile.fileSizeBytes) / 1_048_576.0))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(minWidth: minColW)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
                            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(
                                hoveredTileID == tile.id ? WorkbenchPalette.emerald : Darkroom.hairline, lineWidth: hoveredTileID == tile.id ? 1.5 : 1
                            ))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { inside in hoveredTileID = inside ? tile.id : (hoveredTileID == tile.id ? nil : hoveredTileID) }
                    }
                }
                .frame(minWidth: contentMinW)
                .padding(pad)
            }
        }
    }

    private func footerBar(_ grid: IMSTileGrid) -> some View {
        HStack(spacing: 12) {
            if let hoveredID = hoveredTileID, let tile = grid.tiles.first(where: { $0.id == hoveredID }) {
                Text(verbatim: "F\(tile.id): \(tile.fileName) · \(tile.widthPx)×\(tile.heightPx)×\(tile.sizeZ) Z · \(tile.channelCount) ch")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(WorkbenchPalette.emerald)
                if let x0 = tile.extMinXUm, let y0 = tile.extMinYUm {
                    Text(verbatim: String(format: "Stage (%.1f, %.1f) µm", x0, y0))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                }
            } else {
                Text("Click any raw .ims tile to open its full 16-bit 3D Z-stack in the Metal darkroom · positioned directly from Imaris stage extents")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Darkroom.sidebar)
    }

    private func openTile(_ tile: IMSTilePreview) {
        let appModel = model
        let tileURL = tile.url
        model.confirmDiscardUnsavedWorkIfNeeded {
            appModel.showIMSTileGrid = false
            appModel.reload(urls: [tileURL])
        }
    }

    private func loadGrid(mip: Bool) {
        renderTask?.cancel()
        renderTask = nil
        renderToken += 1
        loadToken += 1
        let token = loadToken
        isLoading = true
        loadError = nil
        mosaicImage = nil
        tileImages = [:]
        let targetURLs = urls
        let t0 = CFAbsoluteTimeGetCurrent()
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<IMSTileGrid, any Error> in
                Result { try IMSTileGridLoader.loadGrid(urls: targetURLs, useMIP: mip) }
            }.value
            guard token == loadToken else { return }
            isLoading = false
            loadElapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            switch result {
            case .success(let loaded):
                grid = loaded
                if visibleChannels.count != loaded.channelLabels.count {
                    visibleChannels = Array(repeating: true, count: loaded.channelLabels.count)
                }
                rerender(loaded)
            case .failure(let err):
                loadError = err.localizedDescription
            }
        }
    }

    private func rerender(_ g: IMSTileGrid) {
        let vis = visibleChannels
        renderToken += 1
        let myToken = renderToken
        renderTask?.cancel()
        renderTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> (CGImage?, [(Int, CGImage)])? in
                if Task.isCancelled { return nil }
                let mosaicCG = IMSTileGridLoader.renderStageMosaicImage(g, visibleChannels: vis, maxEdge: 820)
                if Task.isCancelled { return nil }
                var tiles: [(Int, CGImage)] = []
                tiles.reserveCapacity(g.tiles.count)
                for t in g.tiles {
                    if Task.isCancelled { return nil }
                    if let cg = IMSTileGridLoader.renderTileImage(t, visibleChannels: vis) {
                        tiles.append((t.id, cg))
                    }
                }
                if Task.isCancelled { return nil }
                return (mosaicCG, tiles)
            }
            let rendered = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, myToken == renderToken, let (mosaicCG, tiles) = rendered else { return }
            if let cg = mosaicCG {
                mosaicImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            var dict: [Int: NSImage] = [:]
            dict.reserveCapacity(tiles.count)
            for (id, cg) in tiles {
                dict[id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            tileImages = dict
        }
    }
}
