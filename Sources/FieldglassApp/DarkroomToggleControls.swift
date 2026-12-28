import SwiftUI

// MARK: - Canonical Edge-to-Edge Clickable Darkroom Primitives
//
// Borderless, fixed-height (24 pt compact / 28 pt regular) optical graphite controls:
//   1. DarkroomEyeToggle       — Uniform visibility control (bright `eye` vs muted `eye.slash`)
//   2. DarkroomSwitchToggle    — Compact sliding macOS pill-and-thumb toggle switch
//   3. DarkroomSegmentedSwitch — Recessed-well segmented switcher (`Darkroom.well` + raised borderless thumb)
//   4. DarkroomTogglePill      — Borderless toolbar toggle pill (lit dot only when ON & icon-free; zero hollow rings)
//   5. DarkroomSoloButton      — Unmistakable borderless amber "S" solo button
//   6. DarkroomPopUp           — Borderless `Button + .popover` replacement for native pale macOS `Picker`s
//   7. DarkroomTextFieldStyle  — Recessed `#101011` (`Darkroom.well`) text field + `.darkroomField(height:)`
//   8. CanvasHUDShellModifier  — Neutral opaque obsidian HUD shell (`.canvasHUDShell(cornerRadius:)`)
//   9. DarkroomControlCluster  — Recessed `#101011` toolbar pod for grouped ghost controls
//
// Every control places all visual padding, frames, backgrounds, and `.contentShape(Rectangle())`
// strictly INSIDE `Button.label` so clicking anywhere inside the visible frame triggers it.

private enum DarkroomTogglePalette {
    static let defaultAccent = Color(hex: 0x2FA878)
}

private struct OptionalHelpModifier: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text, !text.isEmpty {
            content.help(Text(verbatim: text))
        } else {
            content
        }
    }
}

// MARK: - 1. DarkroomEyeToggle (Uniform Visibility Control)

struct DarkroomEyeToggle: View {
    let isVisible: Bool
    var label: String? = nil
    var bordered: Bool = true
    var compact: Bool = true
    var helpText: String? = nil
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    init(
        isVisible: Bool,
        label: String? = nil,
        bordered: Bool = true,
        compact: Bool = true,
        helpText: String? = nil,
        action: @escaping () -> Void
    ) {
        self.isVisible = isVisible
        self.label = label
        self.bordered = bordered
        self.compact = compact
        self.helpText = helpText
        self.action = action
    }

    var body: some View {
        let iconColor: Color = isVisible ? Darkroom.text : Darkroom.tertiary
        let textColor: Color = isVisible ? Darkroom.text : Darkroom.tertiary
        let controlHeight: CGFloat = compact ? 24 : 28
        let fillColor: Color = {
            if bordered {
                if isVisible {
                    return Color.white.opacity(isHovered && isEnabled ? 0.16 : 0.11)
                }
                return Color.white.opacity(isHovered && isEnabled ? 0.10 : 0.04)
            }
            return Color.white.opacity(isHovered && isEnabled ? 0.14 : 0.0)
        }()

        let accessibilityTitle = label.flatMap { $0.isEmpty ? nil : $0 } ?? helpText ?? "Visibility"

        Button(action: action) {
            Group {
                if let label {
                    HStack(spacing: 5) {
                        Image(systemName: isVisible ? "eye" : "eye.slash")
                            .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                            .foregroundStyle(iconColor)
                        Text(verbatim: label)
                            .font(.system(size: compact ? 11 : 12, weight: .medium))
                            .foregroundStyle(textColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, compact ? 8 : 10)
                    .frame(height: controlHeight)
                } else {
                    Image(systemName: isVisible ? "eye" : "eye.slash")
                        .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                        .foregroundStyle(iconColor)
                        .frame(width: controlHeight, height: controlHeight)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(fillColor)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: accessibilityTitle))
        .accessibilityValue(isVisible ? "Visible" : "Hidden")
        .accessibilityAddTraits(isVisible ? [.isToggle, .isSelected] : .isToggle)
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

// MARK: - 2. DarkroomSwitchToggle (Sliding Pill-and-Thumb Switch)

struct DarkroomSwitchToggle: View {
    let title: String
    let isOn: Bool
    var compact: Bool = true
    var accent: Color = DarkroomTogglePalette.defaultAccent
    var helpText: String? = nil
    var fill: Bool = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    init(
        title: String,
        isOn: Bool,
        compact: Bool = true,
        accent: Color = DarkroomTogglePalette.defaultAccent,
        helpText: String? = nil,
        fill: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.isOn = isOn
        self.compact = compact
        self.accent = accent
        self.helpText = helpText
        self.fill = fill
        self.action = action
    }

    init(
        _ title: String,
        isOn: Bool,
        compact: Bool = true,
        accent: Color = DarkroomTogglePalette.defaultAccent,
        helpText: String? = nil,
        fill: Bool = false,
        action: @escaping () -> Void
    ) {
        self.init(
            title: title,
            isOn: isOn,
            compact: compact,
            accent: accent,
            helpText: helpText,
            fill: fill,
            action: action
        )
    }

    init(
        _ title: String,
        isOn: Binding<Bool>,
        compact: Bool = true,
        accent: Color = DarkroomTogglePalette.defaultAccent,
        helpText: String? = nil,
        fill: Bool = false
    ) {
        self.init(
            title: title,
            isOn: isOn.wrappedValue,
            compact: compact,
            accent: accent,
            helpText: helpText,
            fill: fill,
            action: { isOn.wrappedValue.toggle() }
        )
    }

    init(
        title: String,
        isOn: Binding<Bool>,
        compact: Bool = true,
        accent: Color = DarkroomTogglePalette.defaultAccent,
        helpText: String? = nil,
        fill: Bool = false
    ) {
        self.init(
            title: title,
            isOn: isOn.wrappedValue,
            compact: compact,
            accent: accent,
            helpText: helpText,
            fill: fill,
            action: { isOn.wrappedValue.toggle() }
        )
    }

    var body: some View {
        let trackFill: Color = isOn
            ? accent
            : Color.white.opacity(isHovered && isEnabled ? 0.20 : 0.14)
        let surfaceFill: Color = fill
            ? Color.white.opacity(isHovered && isEnabled ? 0.05 : 0.0)
            : Color.clear

        Button(action: action) {
            HStack(spacing: fill ? 8 : 6) {
                Text(verbatim: title)
                    .font(.system(size: compact ? 11 : 12, weight: isOn ? .semibold : .medium))
                    .foregroundStyle(isOn || fill || (isHovered && isEnabled) ? Darkroom.text : Darkroom.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: !fill, vertical: false)

                if fill {
                    Spacer(minLength: 8)
                }

                ZStack {
                    Capsule()
                        .fill(trackFill)
                        .frame(width: 26, height: 14)

                    Circle()
                        .fill(Color.white.opacity(isOn ? 0.98 : 0.88))
                        .frame(width: 10, height: 10)
                        .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                        .offset(x: isOn ? 6 : -6)
                }
                .animation(.easeOut(duration: 0.14), value: isOn)
            }
            .frame(maxWidth: fill ? .infinity : nil, alignment: .leading)
            .frame(minHeight: compact ? 24 : 28)
            .background {
                if fill {
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .fill(surfaceFill)
                        .padding(.horizontal, -4)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? [.isToggle, .isSelected] : .isToggle)
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

// MARK: - 3. DarkroomSegmentedSwitch (Recessed Well Segmented Switcher)

struct DarkroomSegmentedSwitch<Value: Hashable>: View {
    private struct SegmentItem {
        let value: Value
        let title: String
        let systemImage: String?
        let dotColor: Color?
    }

    private let items: [SegmentItem]
    let selection: Value
    var compact: Bool = true
    var fill: Bool = false
    var disabledValues: Set<Value> = []
    var helpText: String? = nil
    let onSelect: (Value) -> Void

    @Environment(\.isEnabled) private var isEnabled

    init(
        options: [(value: Value, title: String)],
        selection: Binding<Value>,
        compact: Bool = true,
        fill: Bool = false,
        disabledValues: Set<Value> = [],
        helpText: String? = nil
    ) {
        self.items = options.map { SegmentItem(value: $0.value, title: $0.title, systemImage: nil, dotColor: nil) }
        self.selection = selection.wrappedValue
        self.compact = compact
        self.fill = fill
        self.disabledValues = disabledValues
        self.helpText = helpText
        self.onSelect = { selection.wrappedValue = $0 }
    }

    init(
        options: [(value: Value, title: String)],
        selection: Value,
        compact: Bool = true,
        fill: Bool = false,
        disabledValues: Set<Value> = [],
        helpText: String? = nil,
        onSelect: @escaping (Value) -> Void
    ) {
        self.items = options.map { SegmentItem(value: $0.value, title: $0.title, systemImage: nil, dotColor: nil) }
        self.selection = selection
        self.compact = compact
        self.fill = fill
        self.disabledValues = disabledValues
        self.helpText = helpText
        self.onSelect = onSelect
    }

    init(
        richOptions: [(value: Value, title: String, systemImage: String?, dotColor: Color?)],
        selection: Value,
        compact: Bool = true,
        fill: Bool = false,
        disabledValues: Set<Value> = [],
        helpText: String? = nil,
        onSelect: @escaping (Value) -> Void
    ) {
        self.items = richOptions.map {
            SegmentItem(value: $0.value, title: $0.title, systemImage: $0.systemImage, dotColor: $0.dotColor)
        }
        self.selection = selection
        self.compact = compact
        self.fill = fill
        self.disabledValues = disabledValues
        self.helpText = helpText
        self.onSelect = onSelect
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let isSelected = (item.value == selection)
                let isOptionDisabled = disabledValues.contains(item.value)
                DarkroomSegmentedOptionButton(
                    title: item.title,
                    systemImage: item.systemImage,
                    dotColor: item.dotColor,
                    isSelected: isSelected,
                    compact: compact,
                    fill: fill,
                    isDisabled: isOptionDisabled
                ) {
                    if !isSelected && !isOptionDisabled {
                        onSelect(item.value)
                    }
                }
            }
        }
        .padding(2)
        .frame(maxWidth: fill ? .infinity : nil)
        .frame(height: compact ? 24 : 28)
        .background(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                .fill(Darkroom.well)
        )
        .opacity(isEnabled ? 1.0 : 0.36)
        .animation(.easeOut(duration: 0.12), value: selection)
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

private struct DarkroomSegmentedOptionButton: View {
    let title: String
    let systemImage: String?
    let dotColor: Color?
    let isSelected: Bool
    let compact: Bool
    let fill: Bool
    let isDisabled: Bool
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    var body: some View {
        let effectiveEnabled = isEnabled && !isDisabled
        let fillColor: Color = isSelected
            ? Color.white.opacity(isDisabled ? 0.10 : 0.16)
            : (isHovered && effectiveEnabled ? Color.white.opacity(0.06) : Color.clear)
        let textColor: Color = isDisabled
            ? Darkroom.secondary
            : (isSelected ? Color.white.opacity(0.96) : Darkroom.secondary)

        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: compact ? 10.5 : 11, weight: .medium))
                }
                Text(verbatim: title)
                    .font(.system(size: compact ? 11 : 11.5, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: !fill, vertical: false)
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 5, height: 5)
                }
            }
            .foregroundStyle(textColor)
            .padding(.horizontal, compact ? 7 : 10)
            .frame(maxWidth: fill ? .infinity : nil, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                    .fill(fillColor)
                    .shadow(color: (isSelected && !isDisabled) ? Color.black.opacity(0.35) : .clear, radius: 1, y: 0.5)
            )
            .overlay {
                if isSelected && !isDisabled {
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.14), .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.5
                        )
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? .isSelected : AccessibilityTraits())
    }
}

// MARK: - 4. DarkroomTogglePill (Borderless Toolbar Toggle Pill)

struct DarkroomTogglePill: View {
    let title: String?
    var systemImage: String? = nil
    let isOn: Bool
    var activeTint: Color = DarkroomTogglePalette.defaultAccent
    var compact: Bool = true
    var isLoading: Bool = false
    var helpText: String? = nil
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    init(
        _ title: String?,
        systemImage: String? = nil,
        isOn: Bool,
        activeTint: Color = DarkroomTogglePalette.defaultAccent,
        compact: Bool = true,
        isLoading: Bool = false,
        helpText: String? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isOn = isOn
        self.activeTint = activeTint
        self.compact = compact
        self.isLoading = isLoading
        self.helpText = helpText
        self.action = action
    }

    init(
        title: String?,
        systemImage: String? = nil,
        isOn: Bool,
        activeTint: Color = DarkroomTogglePalette.defaultAccent,
        compact: Bool = true,
        isLoading: Bool = false,
        helpText: String? = nil,
        action: @escaping () -> Void
    ) {
        self.init(
            title,
            systemImage: systemImage,
            isOn: isOn,
            activeTint: activeTint,
            compact: compact,
            isLoading: isLoading,
            helpText: helpText,
            action: action
        )
    }

    var body: some View {
        let fillColor: Color = isOn
            ? activeTint.opacity(isHovered && isEnabled ? 0.24 : 0.18)
            : Color.white.opacity(isHovered && isEnabled ? 0.10 : 0.06)
        let labelColor: Color = isOn ? Color.white.opacity(0.96) : Darkroom.text
        let iconColor: Color = isOn ? activeTint : Darkroom.secondary
        let isIconOnly = (title == nil || title?.isEmpty == true)
        let controlHeight: CGFloat = compact ? 24 : 28
        let accessibilityTitle = title.flatMap { $0.isEmpty ? nil : $0 } ?? helpText ?? "Toggle"

        Button(action: action) {
            HStack(spacing: 5) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.72)
                        .frame(width: 9, height: 9)
                } else if systemImage == nil && isOn {
                    Circle()
                        .fill(activeTint)
                        .frame(width: 5, height: 5)
                }

                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                        .foregroundStyle(iconColor)
                }

                if let title, !title.isEmpty {
                    Text(verbatim: title)
                        .font(.system(size: compact ? 11 : 12, weight: isOn ? .semibold : .medium))
                        .foregroundStyle(labelColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, isIconOnly ? 0 : (compact ? 7.5 : 10))
            .frame(minWidth: isIconOnly ? controlHeight : nil)
            .frame(height: controlHeight)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(fillColor)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: accessibilityTitle))
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? [.isToggle, .isSelected] : .isToggle)
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

// MARK: - 5. DarkroomSoloButton (Borderless Amber Solo Toggle)

struct DarkroomSoloButton: View {
    let isSoloed: Bool
    var compact: Bool = true
    var helpText: String? = nil
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    init(
        isSoloed: Bool,
        compact: Bool = true,
        helpText: String? = nil,
        action: @escaping () -> Void
    ) {
        self.isSoloed = isSoloed
        self.compact = compact
        self.helpText = helpText
        self.action = action
    }

    var body: some View {
        let controlSize: CGFloat = compact ? 24 : 28
        let fillColor: Color = isSoloed
            ? Darkroom.amber.opacity(isHovered && isEnabled ? 0.24 : 0.18)
            : Color.white.opacity(isHovered && isEnabled ? 0.10 : 0.05)
        let textColor: Color = isSoloed ? Darkroom.amber : Darkroom.secondary

        Button(action: action) {
            Text("S")
                .font(.system(size: compact ? 10.5 : 11.5, weight: .bold, design: .monospaced))
                .foregroundStyle(textColor)
                .frame(width: controlSize, height: controlSize)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .fill(fillColor)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: helpText ?? "Solo channel"))
        .accessibilityValue(isSoloed ? "Soloed" : "Not soloed")
        .accessibilityAddTraits(isSoloed ? [.isToggle, .isSelected] : .isToggle)
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

// MARK: - 6. DarkroomPopUp (Borderless Button + Popover Replacement for Native Pickers)

struct DarkroomPopUp<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    let selection: Value
    var prefix: String? = nil
    var compact: Bool = true
    var fill: Bool = false
    var helpText: String? = nil
    let onSelect: (Value) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isOpen = false
    @ViewState private var isHovered = false

    init(
        options: [(value: Value, title: String)],
        selection: Value,
        prefix: String? = nil,
        compact: Bool = true,
        fill: Bool = false,
        helpText: String? = nil,
        onSelect: @escaping (Value) -> Void
    ) {
        self.options = options
        self.selection = selection
        self.prefix = prefix
        self.compact = compact
        self.fill = fill
        self.helpText = helpText
        self.onSelect = onSelect
    }

    init(
        options: [(value: Value, title: String)],
        selection: Binding<Value>,
        prefix: String? = nil,
        compact: Bool = true,
        fill: Bool = false,
        helpText: String? = nil
    ) {
        self.init(
            options: options,
            selection: selection.wrappedValue,
            prefix: prefix,
            compact: compact,
            fill: fill,
            helpText: helpText,
            onSelect: { selection.wrappedValue = $0 }
        )
    }

    private var selectedTitle: String {
        options.first(where: { $0.value == selection })?.title ?? ""
    }

    var body: some View {
        let controlHeight: CGFloat = compact ? 24 : 28
        let fillColor = Color.white.opacity(
            isOpen ? 0.14 : (isHovered && isEnabled ? 0.10 : 0.06)
        )
        let cleanedPrefix = prefix.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " :"))
            return trimmed.isEmpty ? nil : trimmed
        }
        let accessibilityTitle = cleanedPrefix ?? helpText ?? "Selection"

        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                if let prefix, !prefix.isEmpty {
                    Text(verbatim: prefix)
                        .font(.system(size: compact ? 11 : 12, weight: .medium))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(verbatim: selectedTitle)
                    .font(.system(size: compact ? 11 : 12, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if fill {
                    Spacer(minLength: 4)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .padding(.horizontal, compact ? 8 : 10)
            .frame(maxWidth: fill ? .infinity : nil, alignment: .leading)
            .frame(height: controlHeight)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(fillColor)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: accessibilityTitle))
        .accessibilityValue(Text(verbatim: selectedTitle))
        .modifier(OptionalHelpModifier(text: helpText))
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            popoverList
        }
    }

    @ViewBuilder
    private var popoverList: some View {
        let rows = VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                DarkroomPopUpRow(
                    title: option.title,
                    isSelected: option.value == selection
                ) {
                    isOpen = false
                    if option.value != selection {
                        onSelect(option.value)
                    }
                }
            }
        }
        .padding(6)

        Group {
            if options.count > 12 {
                ScrollView {
                    rows
                }
                .frame(maxHeight: 320)
            } else {
                rows
            }
        }
        .frame(minWidth: 156, maxWidth: 300)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }
}

private struct DarkroomPopUpRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.92) : .clear)
                    .frame(width: 12)
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.96) : Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        isSelected
                            ? Darkroom.raised
                            : (isHovered ? Color.white.opacity(0.08) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(isSelected ? .isSelected : AccessibilityTraits())
    }
}

// MARK: - 7. DarkroomTextFieldStyle & .darkroomField(height:)

struct DarkroomFieldModifier: ViewModifier {
    var height: CGFloat = 24
    var cornerRadius: CGFloat = DarkroomMetrics.radiusControl

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, 8)
            .frame(height: height)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Darkroom.well)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
            )
    }
}

struct DarkroomTextFieldStyle: TextFieldStyle {
    var height: CGFloat = 24
    var cornerRadius: CGFloat = DarkroomMetrics.radiusControl

    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .padding(.horizontal, 8)
            .frame(height: height)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Darkroom.well)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
            )
    }
}

extension View {
    func darkroomField(
        height: CGFloat = 24,
        cornerRadius: CGFloat = DarkroomMetrics.radiusControl
    ) -> some View {
        modifier(DarkroomFieldModifier(height: height, cornerRadius: cornerRadius))
    }
}

// MARK: - 8. CanvasHUDShellModifier (.canvasHUDShell)

struct CanvasHUDShellModifier: ViewModifier {
    var cornerRadius: CGFloat = 10

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(Color(hex: 0x1A1A1C).opacity(0.93)))
            .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: Color.black.opacity(0.45), radius: 12, y: 4)
    }
}

extension View {
    func canvasHUDShell(cornerRadius: CGFloat = 10) -> some View {
        modifier(CanvasHUDShellModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - 9. DarkroomControlCluster (Recessed Well Pod for Ghost Toolbar Buttons)

struct DarkroomControlCluster<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) {
            content
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl + 1)
                .fill(Darkroom.well)
        )
    }
}
