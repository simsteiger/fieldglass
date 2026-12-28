import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Sub-Millisecond Per-Cell Forensic Analyzer (mmap FGPTS001)

struct SpatialGeneCellBreakdown: Identifiable, Sendable {
    let id: UInt16
    let name: String
    let colorHex: UInt32
    let countA: Int
    let countB: Int
    let meanStability: Double

    var delta: Int { countB - countA }
}

struct SpatialCellForensics: Sendable {
    let cellA: UInt32
    let cellB: UInt32
    let clickX: Double
    let clickY: Double
    let matchStatus: String
    let maskALabel: String
    let maskBLabel: String
    let errorUm: Float?
    let countA: Int
    let countB: Int
    let unionCount: Int
    let reassignedCount: Int
    let zConflictCount: Int
    let meanStability: Double
    let topGenes: [SpatialGeneCellBreakdown]

    var reassignedFraction: Double {
        unionCount > 0 ? Double(reassignedCount) / Double(unionCount) : 0
    }

    var zConflictFraction: Double {
        unionCount > 0 ? Double(zConflictCount) / Double(unionCount) : 0
    }

    /// Scans the memory-mapped `points.fgpts` buffer directly in ~0.5–1.5 ms for 280k points.
    static func analyze(
        cellA: UInt32,
        cellB: UInt32,
        at coord: PixelCoord,
        spatial: SpatialBundle,
        maskALabel: String,
        maskBLabel: String,
        imageWidth: Int,
        imageHeight: Int
    ) -> SpatialCellForensics {
        var countA = 0
        var countB = 0
        var unionCount = 0
        var reassigned = 0
        var zConflict = 0
        var stabSum = 0.0
        var distinctBForA: Set<UInt32> = []
        var distinctAForB: Set<UInt32> = []
        var geneA: [UInt16: Int] = [:]
        var geneB: [UInt16: Int] = [:]
        var geneStabSum: [UInt16: Double] = [:]
        var geneStabN: [UInt16: Int] = [:]

        if let pts = spatial.points, pts.pointCount > 0 {
            let n = pts.pointCount
            pts.withRawPointBytes { raw in
                guard let base = raw.baseAddress, raw.count >= n * SpatialMappedPoints.recordSize else { return }
                for i in 0..<n {
                    let off = i * 32
                    let pA = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: off + 16, as: UInt32.self))
                    let pB = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: off + 20, as: UInt32.self))
                    let hitA = (cellA > 0 && pA == cellA)
                    let hitB = (cellB > 0 && pB == cellB)
                    if !hitA && !hitB { continue }

                    let gid = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: off + 12, as: UInt16.self))
                    let stab1000 = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: off + 24, as: UInt16.self))
                    let flg = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: off + 26, as: UInt16.self))
                    let stab = Double(stab1000) / 1000.0

                    unionCount += 1
                    stabSum += stab
                    if hitA {
                        countA += 1
                        geneA[gid, default: 0] += 1
                        if pB > 0 { distinctBForA.insert(pB) }
                    }
                    if hitB {
                        countB += 1
                        geneB[gid, default: 0] += 1
                        if pA > 0 { distinctAForB.insert(pA) }
                    }
                    if pA != pB || (flg & SpatialPointGPU.flagReassigned) != 0 {
                        reassigned += 1
                    }
                    if (flg & SpatialPointGPU.flagVerticalZConflict) != 0 {
                        zConflict += 1
                    }
                    geneStabSum[gid, default: 0] += stab
                    geneStabN[gid, default: 0] += 1
                }
            }
        }

        let status: String
        if cellA > 0 && cellB == 0 {
            status = "Mask A Only"
        } else if cellA == 0 && cellB > 0 {
            status = "Novel in Mask B"
        } else if distinctBForA.count >= 2 {
            status = "Split in Mask B (\(distinctBForA.count))"
        } else if distinctAForB.count >= 2 {
            status = "Merged in Mask A (\(distinctAForB.count))"
        } else if cellA > 0 && cellB > 0 {
            status = "1:1 Matched"
        } else {
            status = "Background"
        }

        let geneLookup: [UInt16: SpatialGeneDescriptor] = Dictionary(
            uniqueKeysWithValues: spatial.genes.map { ($0.id, $0) }
        )
        let allGids = Set(geneA.keys).union(geneB.keys)
        let topGenes: [SpatialGeneCellBreakdown] = allGids.map { gid in
            let desc = geneLookup[gid]
            let nG = max(1, geneStabN[gid] ?? 1)
            return SpatialGeneCellBreakdown(
                id: gid,
                name: desc?.name ?? "Gene #\(gid)",
                colorHex: desc?.colorHex ?? 0x38BDF8,
                countA: geneA[gid] ?? 0,
                countB: geneB[gid] ?? 0,
                meanStability: (geneStabSum[gid] ?? 0) / Double(nG)
            )
        }
        .sorted { lhs, rhs in
            let lTot = lhs.countA + lhs.countB
            let rTot = rhs.countA + rhs.countB
            if lTot != rTot { return lTot > rTot }
            return lhs.name < rhs.name
        }
        .prefix(6)
        .map { $0 }

        let errUm = spatial.errorMap?.errorUm(
            atImageX: Double(coord.x),
            y: Double(coord.y),
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )

        return SpatialCellForensics(
            cellA: cellA,
            cellB: cellB,
            clickX: Double(coord.x),
            clickY: Double(coord.y),
            matchStatus: status,
            maskALabel: maskALabel,
            maskBLabel: maskBLabel,
            errorUm: errUm,
            countA: countA,
            countB: countB,
            unionCount: unionCount,
            reassignedCount: reassigned,
            zConflictCount: zConflict,
            meanStability: unionCount > 0 ? stabSum / Double(unionCount) : 1.0,
            topGenes: topGenes
        )
    }
}

// MARK: - Sleek Floating Spatial Ribbon on Top of Canvas

struct SpatialCanvasTopRibbon: View {
    let model: AppModel
    let spatial: SpatialBundle?
    var maxWidth: CGFloat? = nil

    private var activeROIIndex: Int? {
        guard let spatial, let sel = model.selectedPriorityROIID else { return nil }
        return spatial.priorityROIs.firstIndex(where: { $0.id == sel })
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ribbonRow
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.black.opacity(0.82)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14)))
                .shadow(color: .black.opacity(0.50), radius: 10, y: 3)

            ScrollView(.horizontal, showsIndicators: false) {
                ribbonRow
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(Capsule().fill(Color.black.opacity(0.82)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14)))
            .shadow(color: .black.opacity(0.50), radius: 10, y: 3)
            .frame(maxWidth: maxWidth ?? .infinity)
        }
        .frame(maxWidth: maxWidth)
    }

    @ViewBuilder
    private var ribbonRow: some View {
        let hasSpatialOnlyPills = spatial != nil && (model.canShowDualMask || model.canShowSpatialPoints || model.canShowErrorHeatmap)
        let hasMiddlePills = hasSpatialOnlyPills || !model.bigWarpLandmarks.isEmpty
        HStack(spacing: 6) {
            if model.canCompare {
                Group {
                    ribbonPill("Wipe", shortcut: "W", active: model.activeCompare == .wipe) {
                        model.toggleCompare(.wipe)
                    }
                    ribbonPill("Anaglyph", shortcut: nil, active: model.activeCompare == .anaglyph) {
                        model.toggleCompare(.anaglyph)
                    }
                    ribbonPill("Overlay", shortcut: nil, active: model.activeCompare == .partnerOverlay) {
                        model.toggleCompare(.partnerOverlay)
                    }
                    ribbonPill("Residual", shortcut: "D", active: model.activeCompare == .difference) {
                        model.toggleCompare(.difference)
                    }
                    ribbonPill("Blink", shortcut: nil, active: model.showPartnerBlink) {
                        model.togglePartnerBlink()
                    }
                    .help("Blink full-frame Primary ↔ Partner (Space)")
                }
            }
            if model.canSplitGrid {
                ribbonPill("Grid", shortcut: "G", active: model.splitGrid) {
                    model.toggleSplitGrid()
                }
                .help("Cross-Modality Synchronized Split Grid: all Primary + Confocal channels side-by-side (G)")
            }
            if model.splitGrid && model.hasExternalPartnerChannels {
                Divider().frame(height: 14).overlay(Darkroom.hairline)
                ForEach(SplitGridScope.allCases, id: \.self) { scope in
                    ribbonPill(scope.rawValue, shortcut: nil, active: model.splitGridScope == scope) {
                        model.setSplitGridScope(scope)
                    }
                }
            }
            if (model.canCompare || model.canSplitGrid) && hasMiddlePills {
                Divider().frame(height: 14).overlay(Darkroom.hairline)
            }

            if spatial != nil, model.canShowDualMask {
                ribbonPill("Dual Masks", shortcut: nil, active: model.showDualMaskOverlay) {
                    model.toggleDualMaskOverlay()
                }
            }
            if spatial != nil, model.canShowSpatialPoints {
                ribbonPill("RNA", shortcut: nil, active: model.showSpatialPoints) {
                    model.toggleSpatialPoints()
                }
            }
            if spatial != nil, model.canShowErrorHeatmap {
                ribbonPill("Err", shortcut: nil, active: model.showRegistrationErrorHeatmap) {
                    model.toggleRegistrationErrorHeatmap()
                }
            }
            if !model.bigWarpLandmarks.isEmpty {
                ribbonPill("Pts", shortcut: nil, active: model.showBigWarpLandmarks) {
                    model.toggleBigWarpLandmarks()
                }
                .help("Show/hide \(model.bigWarpLandmarks.count) BigWarp registration landmarks on canvas")
            }

            if let spatial, !spatial.priorityROIs.isEmpty {
                Divider().frame(height: 14).overlay(Darkroom.hairline)
                HStack(spacing: 3) {
                    Button {
                        stepROI(delta: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Darkroom.text)
                    .help("Previous Priority ROI")

                    Button {
                        if let idx = activeROIIndex {
                            model.flyToPriorityROI(spatial.priorityROIs[idx])
                        } else if let first = spatial.priorityROIs.first {
                            model.flyToPriorityROI(first)
                        }
                    } label: {
                        let labelStr = activeROIIndex.map { "ROI #\($0 + 1)/\(spatial.priorityROIs.count)" }
                            ?? "\(spatial.priorityROIs.count) ROIs"
                        Text(verbatim: labelStr)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color(red: 0.22, green: 0.86, blue: 0.98))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Jump to ranked Priority Acquisition ROI U(r)")

                    Button {
                        stepROI(delta: 1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Darkroom.text)
                    .help("Next Priority ROI")
                }
                .padding(.horizontal, 4)
            }

            if !model.partnerNudge.isIdentity {
                Button {
                    model.openSpatialWorkbench(tab: .registration)
                } label: {
                    Text(verbatim: String(format: "Offset %.0f,%.0f", model.partnerNudge.dxPx, model.partnerNudge.dyPx))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Darkroom.amber.opacity(0.20)))
                        .foregroundStyle(Darkroom.amber)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Active registration offset — open Spatial Imaging to save or reset alignment")
            }

            Divider().frame(height: 14).overlay(Darkroom.hairline)

            Button {
                model.openSpatialWorkbench()
            } label: {
                Label("Spatial Imaging", systemImage: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpatialWorkbench))
            .help("Open Spatial Imaging (⌥⌘X)")
        }
    }

    private func ribbonPill(_ title: String, shortcut: String?, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(active ? Color.black.opacity(0.65) : Darkroom.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(active ? Color.white.opacity(0.92) : Color.white.opacity(0.08)))
            .foregroundStyle(active ? Color.black : Darkroom.text)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func stepROI(delta: Int) {
        guard let rois = spatial?.priorityROIs, !rois.isEmpty else { return }
        let nextIdx: Int
        if let cur = activeROIIndex {
            nextIdx = (cur + delta + rois.count) % rois.count
        } else {
            nextIdx = delta >= 0 ? 0 : rois.count - 1
        }
        model.flyToPriorityROI(rois[nextIdx])
    }
}

// MARK: - Interactive Spatial Cell Forensic Card (Click Any Cell on Canvas)

struct SpatialCellInspectorCard: View {
    let model: AppModel
    let forensics: SpatialCellForensics

    private var statusColor: Color {
        if forensics.matchStatus.hasPrefix("1:1") { return WorkbenchPalette.emerald }
        if forensics.matchStatus.hasPrefix("Split") { return Color(red: 0.20, green: 0.86, blue: 0.98) }
        if forensics.matchStatus.hasPrefix("Merged") { return Darkroom.amber }
        return Color(red: 0.98, green: 0.45, blue: 0.55)
    }

    private var stabilityColor: Color {
        if forensics.meanStability >= 0.75 { return WorkbenchPalette.emerald }
        if forensics.meanStability >= 0.45 { return Darkroom.amber }
        return WorkbenchPalette.red
    }

    private var existingVerdict: SpatialAdjudicationVerdict? {
        guard let sb = model.spatialBundle else { return nil }
        return sb.adjudications.last(where: {
            (forensics.cellA > 0 && $0.cellIdA == forensics.cellA)
            || (forensics.cellB > 0 && $0.cellIdB == forensics.cellB)
        })?.verdict
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "A #\(forensics.cellA > 0 ? "\(forensics.cellA)" : "—")  ↔  B #\(forensics.cellB > 0 ? "\(forensics.cellB)" : "—")")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        Text(verbatim: forensics.matchStatus)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(statusColor.opacity(0.14)))
                            .lineLimit(1)
                        Text(verbatim: "(\(Int(forensics.clickX)), \(Int(forensics.clickY)))")
                        if let err = forensics.errorUm {
                            Text(verbatim: String(format: "Δ %.2f µm", err))
                                .foregroundStyle(err > 1.5 ? WorkbenchPalette.red : WorkbenchPalette.emerald)
                        }
                    }
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    model.clearSpatialCellSelection()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss cell inspector (Esc)")
            }

            HStack(spacing: 6) {
                miniKPI("RNA (A / B)", "\(forensics.countA) / \(forensics.countB)", Darkroom.text)
                miniKPI("Mean S_mc", String(format: "%.2f", forensics.meanStability), stabilityColor)
                miniKPI("Reassigned", String(format: "%.0f%%", forensics.reassignedFraction * 100),
                        forensics.reassignedFraction > 0.3 ? Darkroom.amber : WorkbenchPalette.emerald)
            }

            if !forensics.topGenes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Top Genes")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        Text("A / B")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    let maxCnt = max(1, forensics.topGenes.map { max($0.countA, $0.countB) }.max() ?? 1)
                    ForEach(forensics.topGenes) { g in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color(hex: g.colorHex))
                                .frame(width: 6, height: 6)
                            Text(verbatim: g.name)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                                .frame(width: 82, alignment: .leading)
                            GeometryReader { geo in
                                let wA = geo.size.width * CGFloat(g.countA) / CGFloat(maxCnt)
                                let wB = geo.size.width * CGFloat(g.countB) / CGFloat(maxCnt)
                                VStack(alignment: .leading, spacing: 1.5) {
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Color(red: 0.22, green: 0.78, blue: 0.98).opacity(0.85))
                                        .frame(width: max(2, wA), height: 3.5)
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Color(red: 0.98, green: 0.80, blue: 0.16).opacity(0.85))
                                        .frame(width: max(2, wB), height: 3.5)
                                }
                            }
                            .frame(height: 9)
                            Text(verbatim: "\(g.countA) / \(g.countB)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(g.countA != g.countB ? Darkroom.amber : Darkroom.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(minWidth: 72, alignment: .trailing)
                        }
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.035)))
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("Adjudicate")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    if let v = existingVerdict {
                        Text(verbatim: "✓ \(v.label)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                    }
                }
                HStack(spacing: 4) {
                    verdictChip("Genuine", .genuineCoexpression)
                    verdictChip("Overlap", .verticalOverlap)
                    verdictChip("Merge", .segMerge)
                    verdictChip("Expand", .segExpansion)
                    verdictChip("RegErr", .regError)
                }
            }
        }
        .padding(12)
        .frame(width: 320)
        .background(RoundedRectangle(cornerRadius: 11).fill(Darkroom.sidebar.opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Darkroom.hairline))
        .shadow(color: .black.opacity(0.55), radius: 14, y: 5)
    }

    private func miniKPI(_ title: String, _ value: String, _ accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.tertiary)
            Text(verbatim: value)
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.card))
    }

    private func verdictChip(_ title: String, _ verdict: SpatialAdjudicationVerdict) -> some View {
        let active = existingVerdict == verdict
        return Button {
            model.recordSpatialAdjudication(
                roiID: model.selectedPriorityROIID,
                cellIdA: forensics.cellA > 0 ? forensics.cellA : nil,
                cellIdB: forensics.cellB > 0 ? forensics.cellB : nil,
                xPx: forensics.clickX,
                yPx: forensics.clickY,
                verdict: verdict,
                note: "Canvas cell click"
            )
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4.5)
                .background(RoundedRectangle(cornerRadius: 5).fill(active ? WorkbenchPalette.emerald.opacity(0.24) : Color.white.opacity(0.08)))
                .foregroundStyle(active ? WorkbenchPalette.emerald : Darkroom.text)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Record '\(verdict.label)' to adjudications.jsonl")
    }
}
