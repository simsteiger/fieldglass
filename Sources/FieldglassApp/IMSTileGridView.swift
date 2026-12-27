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

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text("Reading \(urls.count) raw .ims pyramid headers & stage coordinates…")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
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
                Label("Run dips process…", systemImage: "play.rectangle")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            Button {
                model.toggleSubwindowFloating(.imsTileGrid)
            } label: {
                let isPinned = model.isSubwindowFloating(.imsTileGrid)
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSubwindowFloating(.imsTileGrid)))
            .help(model.isSubwindowFloating(.imsTileGrid) ? "Unpin Tile Grid" : "Pin Tile Grid above canvas")

            Button("Done") { model.closeSubwindow(.imsTileGrid) }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .keyboardShortcut(.cancelAction)
                .help("Close Raw .ims Tile Grid (Esc)")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Darkroom.sidebar)
    }

    private func toolbar(_ grid: IMSTileGrid) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(DisplayMode.allCases, id: \.self) { m in
                    Button { displayMode = m } label: {
                        Text(verbatim: m.rawValue)
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: displayMode == m))
                }
            }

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

            Button {
                useMIP.toggle()
                loadGrid(mip: useMIP)
            } label: {
                Label(useMIP ? "MIP (All Z)" : "Mid-Z Slice", systemImage: "square.3.layers.3d")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: useMIP))
            .help("Toggle fast pyramid Max Intensity Projection across all Z slices")

            if displayMode == .stageMosaic {
                Button { showBorders.toggle() } label: {
                    Label("Tile Borders", systemImage: "square.dashed")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showBorders))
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
                                                .font(.system(size: 9, design: .monospaced))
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
                            .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(
                                hoveredTileID == tile.id ? WorkbenchPalette.emerald : Darkroom.hairline, lineWidth: hoveredTileID == tile.id ? 1.5 : 1
                            ))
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
        model.showIMSTileGrid = false
        model.reload(urls: [tile.url])
    }

    private func loadGrid(mip: Bool) {
        loadToken += 1
        let token = loadToken
        isLoading = true
        loadError = nil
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
        if let cg = IMSTileGridLoader.renderStageMosaicImage(g, visibleChannels: vis, maxEdge: 820) {
            mosaicImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        var dict: [Int: NSImage] = [:]
        for t in g.tiles {
            if let cg = IMSTileGridLoader.renderTileImage(t, visibleChannels: vis) {
                dict[t.id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        tileImages = dict
    }
}
