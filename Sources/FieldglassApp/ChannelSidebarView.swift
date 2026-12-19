import SwiftUI
import FieldglassCore

struct ChannelSidebarView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let bundle = model.bundle {
                BundleHeader(model: model, bundle: bundle)
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                ScrollView {
                    VStack(spacing: 10) {
                        if bundle.isLabelMask {
                            LabelMaskCard(bundle: bundle)
                        } else {
                            ForEach(bundle.channels.indices, id: \.self) { i in
                                ChannelCard(model: model, index: i, channel: bundle.channels[i])
                            }
                        }
                    }
                    .padding(10)
                }
                .scrollIndicators(.never)
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                ShortcutFooter(hasRaw: bundle.hasAnyRawSibling || bundle.dipsStages.count > 1)
            }
        }
        .background(Darkroom.sidebar)
    }
}

// MARK: - Header

private struct BundleHeader: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(bundle.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(bundle.sourceDirectory.path)
            HStack(alignment: .top, spacing: 6) {
                Text(verbatim: AppModel.metadataLine(for: bundle))
                    .font(Darkroom.mono)
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let info = bundle.dipsInfo {
                    DIPSInfoButton(bundle: bundle, info: info)
                }
            }

            if bundle.isLabelMask {
                LabelMaskBadge(cells: bundle.maskCellCount)
            }

            if bundle.dipsStages.count > 1 {
                DIPSStageBar(model: model, stages: bundle.dipsStages)
            }

            if let overview = bundle.dipsOverview {
                DIPSPipelineStepper(model: model, overview: overview)
            }

            WorkbenchControlRow(model: model, bundle: bundle)

            if let table = bundle.cellTable {
                CellPopulationStrip(model: model, table: table)
            }

            if model.canLoadSiblings {
                Button {
                    model.loadSiblingStack()
                } label: {
                    Label("Load Siblings · \(model.siblingChannelURLs.count) ch  ⌘L", systemImage: "square.stack.3d.up.fill")
                }
                .buttonStyle(EmeraldPillStyle())
                .help(model.siblingChannelURLs.map(\.lastPathComponent).joined(separator: "\n"))
            }

            HStack(spacing: 6) {
                Text(model.zoomBadge)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.07)))
                    .foregroundStyle(Darkroom.secondary)
                if bundle.isLabelMask {
                    EmptyView()
                } else if bundle.isStandardRGB {
                    Button("Linear 0–65535") { model.resetLinearAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Restore true photo colours (linear, γ 1)")
                } else {
                    Button("Auto 1–99%") { model.autoWindowAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Reset every channel to its 1st–99th percentile window (A)")
                    Button {
                        model.toggleContrastLock()
                    } label: {
                        Image(systemName: model.isContrastLocked ? "lock.fill" : "lock.open")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isContrastLocked))
                    .help(model.isContrastLocked ? "Contrast locked across FOVs (⌘K to unlock)" : "Lock current B/W, γ, tint & LUT across FOVs (⌘K)")
                }
                Button {
                    model.toggleClipOverlay()
                } label: {
                    Label("Clip", systemImage: "exclamationmark.square")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showClipOverlay))
                .help("Highlight 65535 pixels on visible channels (C)")
                MasksToggleButton(model: model, bundle: bundle)
                Spacer(minLength: 0)
                if bundle.dipsStages.count > 1 || bundle.isLabelMask {
                    EmptyView()
                } else if bundle.hasAnyRawSibling {
                    Button {
                        model.toggleRawBlink()
                    } label: {
                        Text(model.showRaw ? "RAW" : "Raw Blink")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showRaw))
                    .help("Blink between corrected and same-shape raw sibling (Space)")
                } else if !bundle.isStandardRGB && !bundle.hasMaskOverlay {
                    Text("No raw sibling")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                        .help("No raw file with identical dimensions was found next to these channels")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 34) // clear the transparent title bar
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Label mask card (standalone *_mask.tif: no B/W sliders)

private struct LabelMaskCard: View {
    let bundle: ChannelBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Cellpose label mask")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text(verbatim: "\(Fmt.grouped(bundle.maskCellCount)) labelled cells · background = 0")
                .font(Darkroom.mono)
                .foregroundStyle(Darkroom.secondary)
            Text("Each cell gets a stable vivid colour with a bright 1-px border. Hover to read its Cell #ID; Copy, Export and Fiji work as usual.")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
    }
}

// MARK: - Channel card

private struct ChannelCard: View {
    let model: AppModel
    let index: Int
    let channel: LoadedChannel

    private var d: ChannelDisplaySettings { channel.display }
    private var useFullAxis: Bool { model.usesFullAxis(channel) }
    @ViewState private var isEditingWindow = false
    @ViewState private var blackText = ""
    @ViewState private var whiteText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Keycap(text: "\(index + 1)")
                VStack(alignment: .leading, spacing: 1) {
                    Text(channel.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    Text(channel.plane.url.lastPathComponent)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if channel.stats.hasClipWarning || d.isWhiteAtCeiling {
                    ClipPill(count: channel.stats.clippedHighCount)
                }
                SwatchButton(tint: d.tint) { model.setTint(index, $0) }
                Button {
                    model.toggleVisibility(index)
                } label: {
                    Image(systemName: d.isVisible ? "eye" : "eye.slash")
                        .frame(width: 16)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Toggle channel (\(index + 1))")
                Button("S") { model.solo(index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSoloed(index)))
                    .help("Solo channel (⌥\(index + 1))")
            }

            HistogramControlView(
                adaptiveBins: channel.stats.adaptiveBins,
                adaptiveMin: channel.stats.adaptiveDomainMin,
                adaptiveMax: channel.stats.adaptiveDomainMax,
                fullBins: channel.stats.displayBins,
                useFullAxis: useFullAxis,
                tint: d.tint.color,
                black: d.blackPoint,
                white: d.whitePoint,
                p01: channel.stats.p01,
                p99: channel.stats.p99
            ) { black, white in
                model.setWindow(index, black: black, white: white)
            }

            HStack(spacing: 6) {
                if isEditingWindow {
                    windowEditor
                } else {
                    Text("\(Fmt.grouped(d.blackPoint)) — \(Fmt.grouped(d.whitePoint))")
                        .foregroundStyle(Darkroom.text)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { beginEditing() }
                        .help("Double-click to type exact uint16 black / white values")
                }
                Spacer()
                Text("p01–p99 \(Fmt.grouped(channel.stats.p01))–\(Fmt.grouped(channel.stats.p99))")
                    .foregroundStyle(Darkroom.tertiary)
            }
            .font(Darkroom.mono)
            .monospacedDigit()

            Text("med \(Fmt.grouped(channel.stats.median)) · max \(Fmt.grouped(channel.stats.maxValue))")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .monospacedDigit()

            HStack(spacing: 8) {
                Text("γ")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                Slider(
                    value: Binding(get: { Double(d.gamma) }, set: { model.setGamma(index, Float($0)) }),
                    in: 0.25...3.0
                )
                .controlSize(.mini)
                Text(String(format: "%.2f", d.gamma))
                    .font(Darkroom.mono)
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 32, alignment: .trailing)
                    .onTapGesture(count: 2) { model.setGamma(index, 1.0) }
                    .help("Double-click to reset γ to 1.00")
            }

            LUTSwitcher(selection: d.lut) { model.setLUT(index, $0) }

            HStack(spacing: 6) {
                Button("1–99%") { model.applyPreset(.p1to99, channel: index) }
                    .help("Window to 1st–99th percentile, γ 1.00")
                Button("Log") { model.applyPreset(.log, channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: abs(d.gamma - WindowPreset.logGamma) < 0.001))
                    .help("1st–99th percentile with log-like γ 0.45 (lifts faint signal)")
                Button("Full") { model.applyPreset(.full, channel: index) }
                    .help("Window to full data range, γ 1.00")
                if model.bundle?.isStandardRGB == true {
                    Button("Linear") { model.resetLinear(index) }
                        .help("Reset Linear 0–65535 (true photo colour)")
                }
                Spacer(minLength: 4)
                Button {
                    model.toggleFullAxis(channel)
                } label: {
                    Text(useFullAxis ? "Axis 16-bit" : "Axis Data")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: useFullAxis))
                .help(useFullAxis
                      ? "Histogram spans 0–65,535. Click for the data-adaptive axis."
                      : "Histogram spans the data (\(Fmt.grouped(channel.stats.adaptiveDomainMin))–\(Fmt.grouped(channel.stats.adaptiveDomainMax))). Click for the full 16-bit axis.")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
        .opacity(d.isVisible ? 1 : 0.55)
    }

    // MARK: Numeric B/W entry (Return commits, Esc cancels)

    private func beginEditing() {
        blackText = String(d.blackPoint)
        whiteText = String(d.whitePoint)
        isEditingWindow = true
    }

    private func commitEditing() {
        let digits = { (s: String) in s.filter(\.isNumber) }
        if let lo = Int(digits(blackText)), let hi = Int(digits(whiteText)) {
            let black = UInt16(clamping: lo)
            let white = UInt16(clamping: hi)
            model.setWindow(index, black: min(black, white), white: max(black, white))
        }
        isEditingWindow = false
    }

    private var windowEditor: some View {
        HStack(spacing: 4) {
            field($blackText, prompt: "black")
            Text("—").foregroundStyle(Darkroom.tertiary)
            field($whiteText, prompt: "white")
            Button { commitEditing() } label: { Image(systemName: "checkmark") }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Apply (Return)")
        }
        .onExitCommand { isEditingWindow = false }
    }

    private func field(_ text: Binding<String>, prompt: String) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.plain)
            .font(Darkroom.mono)
            .multilineTextAlignment(.trailing)
            .frame(width: 58)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.22)))
            .onSubmit { commitEditing() }
    }
}

/// Compact LUT switcher: two rows of three (Tint · Gray · Fire / Viridis · Cyan · Inv).
private struct LUTSwitcher: View {
    let selection: ChannelLUT
    let onPick: (ChannelLUT) -> Void

    private var rows: [[ChannelLUT]] {
        let all = ChannelLUT.allCases
        return stride(from: 0, to: all.count, by: 3).map { Array(all[$0..<min($0 + 3, all.count)]) }
    }

    var body: some View {
        VStack(spacing: 2) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 2) {
                    ForEach(row, id: \.self) { lut in
                        Button {
                            onPick(lut)
                        } label: {
                            HStack(spacing: 5) {
                                LUTSwatch(lut: lut).frame(width: 14, height: 6)
                                Text(lut.shortLabel)
                                    .font(.system(size: 10.5, weight: lut == selection ? .semibold : .regular))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3)
                            .foregroundStyle(lut == selection ? Color.black.opacity(0.85) : Darkroom.secondary)
                            .background(RoundedRectangle(cornerRadius: 5).fill(lut == selection ? Color.white.opacity(0.86) : Color.clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(LUTSwatch.help(for: lut))
                    }
                }
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.25)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
    }
}

private struct Keycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(Darkroom.text)
            .frame(width: 20, height: 20)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08)))
            .overlay(
                RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.16))
            )
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 1).fill(Color.white.opacity(0.12)).frame(height: 1.5).padding(.horizontal, 3)
            }
    }
}

private struct ClipPill: View {
    let count: Int

    var body: some View {
        Text("65535 CLIP")
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .padding(.horizontal, 5).padding(.vertical, 2)
            .foregroundStyle(Darkroom.amber)
            .background(Capsule().fill(Darkroom.amber.opacity(0.16)))
            .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.4)))
            .help(count > 0 ? "\(Fmt.grouped(count)) pixels are saturated at 65535" : "White point is at the 65535 ceiling")
    }
}

private struct SwatchButton: View {
    let tint: ChannelTint
    let onPick: (ChannelTint) -> Void
    @ViewState private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Circle()
                .fill(tint.color)
                .frame(width: 14, height: 14)
                .overlay(Circle().strokeBorder(Color.white.opacity(0.3)))
        }
        .buttonStyle(.plain)
        .help("Channel tint: \(tint.name)")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Tint")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(64), spacing: 6), count: 4), spacing: 6) {
                    ForEach(ChannelTint.presets, id: \.self) { preset in
                        Button {
                            onPick(preset)
                            isPresented = false
                        } label: {
                            VStack(spacing: 4) {
                                Circle().fill(preset.color).frame(width: 18, height: 18)
                                    .overlay(Circle().strokeBorder(preset == tint ? Color.white : Color.white.opacity(0.2),
                                                                   lineWidth: preset == tint ? 2 : 1))
                                Text(preset.name).font(.system(size: 9.5)).foregroundStyle(Darkroom.secondary)
                            }
                            .frame(width: 64, height: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(12)
            .background(Darkroom.card)
        }
    }
}

private struct ShortcutFooter: View {
    let hasRaw: Bool

    var body: some View {
        Text("1–6 · ⌥1–6 solo · A auto · C clip · B bar · R ruler · G grid · [ ] Z · \\ play · Tab\(hasRaw ? " · Space blink" : "")")
            .font(.system(size: 9.5))
            .foregroundStyle(Darkroom.tertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
