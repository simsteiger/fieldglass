import SwiftUI

// MARK: - Canonical Edge-to-Edge Clickable Darkroom Toggle Primitives
//
// Five unambiguous toggle controls replacing ad-hoc text-flipping buttons ("On"/"Off", "Show"/"Hidden"):
//   1. DarkroomEyeToggle       — Uniform visibility control (bright `eye` vs muted `eye.slash`)
//   2. DarkroomSwitchToggle    — Compact sliding macOS pill-and-thumb toggle switch
//   3. DarkroomSegmentedSwitch — Clean 2- or 3-option segmented pill switcher
//   4. DarkroomTogglePill      — Compact toolbar toggle pill with lit dot + tinted border when ON
//   5. DarkroomSoloButton      — Unmistakable amber/gold "S" solo button
//
// Every control places all visual padding, frames, backgrounds, and `.contentShape(Rectangle())`
// strictly INSIDE `Button.label` so clicking anywhere inside the visible frame triggers it.

private enum DarkroomTogglePalette {
    static let defaultAccent = Color(red: 0.22, green: 0.80, blue: 0.62)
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
        let fillColor: Color = {
            if bordered {
                if isVisible {
                    return Color.white.opacity(isHovered && isEnabled ? 0.17 : 0.13)
                }
                return Color.white.opacity(isHovered && isEnabled ? 0.08 : 0.04)
            }
            return Color.white.opacity(isHovered && isEnabled ? 0.09 : 0.0)
        }()
        let borderColor: Color = {
            guard bordered else { return Color.clear }
            if isVisible {
                return Color.white.opacity(isHovered && isEnabled ? 0.34 : 0.28)
            }
            return Color.white.opacity(isHovered && isEnabled ? 0.15 : 0.09)
        }()

        Button(action: action) {
            Group {
                if let label {
                    HStack(spacing: 4.5) {
                        Image(systemName: isVisible ? "eye" : "eye.slash")
                            .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                            .foregroundStyle(iconColor)
                        Text(verbatim: label)
                            .font(.system(size: compact ? 11 : 12, weight: .medium))
                            .foregroundStyle(textColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, compact ? 7.5 : 10)
                    .padding(.vertical, compact ? 4 : 5.5)
                    .frame(minHeight: compact ? 22 : 26)
                } else {
                    Image(systemName: isVisible ? "eye" : "eye.slash")
                        .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                        .foregroundStyle(iconColor)
                        .frame(minWidth: compact ? 24 : 28, minHeight: compact ? 22 : 26)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .strokeBorder(borderColor, lineWidth: bordered ? 1 : 0)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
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
        let trackStroke: Color = isOn
            ? Color.white.opacity(0.22)
            : Color.white.opacity(0.14)
        let surfaceFill: Color = fill
            ? Color.white.opacity(isHovered && isEnabled ? 0.08 : 0.0)
            : Color.white.opacity(isHovered && isEnabled ? 0.09 : 0.045)
        let surfaceBorder: Color = fill
            ? Color.clear
            : (isOn ? accent.opacity(0.32) : Color.white.opacity(isHovered && isEnabled ? 0.18 : 0.10))

        Button(action: action) {
            HStack(spacing: fill ? 8 : 6) {
                Text(verbatim: title)
                    .font(.system(size: compact ? 11 : 12, weight: isOn ? .semibold : .medium))
                    .foregroundStyle(isOn || fill ? Darkroom.text : Darkroom.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: !fill, vertical: false)

                if fill {
                    Spacer(minLength: 8)
                }

                ZStack {
                    Capsule()
                        .fill(trackFill)
                        .overlay(Capsule().strokeBorder(trackStroke, lineWidth: 0.7))
                        .frame(width: 26, height: 14)

                    Circle()
                        .fill(Color.white.opacity(isOn ? 0.98 : 0.86))
                        .frame(width: 10, height: 10)
                        .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                        .offset(x: isOn ? 6 : -6)
                }
                .animation(.easeOut(duration: 0.14), value: isOn)
            }
            .frame(maxWidth: fill ? .infinity : nil, alignment: .leading)
            .padding(.horizontal, compact ? 7 : 9)
            .padding(.vertical, fill ? 5 : (compact ? 4 : 5.5))
            .frame(minHeight: compact ? 22 : 26)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(surfaceFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .strokeBorder(surfaceBorder, lineWidth: fill ? 0 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

// MARK: - 3. DarkroomSegmentedSwitch (2- or 3-Option Segmented Pill Switcher)

struct DarkroomSegmentedSwitch<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    let selection: Value
    var compact: Bool = true
    var disabledValues: Set<Value> = []
    var helpText: String? = nil
    let onSelect: (Value) -> Void

    @Environment(\.isEnabled) private var isEnabled

    init(
        options: [(value: Value, title: String)],
        selection: Binding<Value>,
        compact: Bool = true,
        disabledValues: Set<Value> = [],
        helpText: String? = nil
    ) {
        self.options = options
        self.selection = selection.wrappedValue
        self.compact = compact
        self.disabledValues = disabledValues
        self.helpText = helpText
        self.onSelect = { selection.wrappedValue = $0 }
    }

    init(
        options: [(value: Value, title: String)],
        selection: Value,
        compact: Bool = true,
        disabledValues: Set<Value> = [],
        helpText: String? = nil,
        onSelect: @escaping (Value) -> Void
    ) {
        self.options = options
        self.selection = selection
        self.compact = compact
        self.disabledValues = disabledValues
        self.helpText = helpText
        self.onSelect = onSelect
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let isSelected = (option.value == selection)
                let isOptionDisabled = disabledValues.contains(option.value)
                DarkroomSegmentedOptionButton(
                    title: option.title,
                    isSelected: isSelected,
                    compact: compact,
                    isDisabled: isOptionDisabled
                ) {
                    if !isSelected && !isOptionDisabled {
                        onSelect(option.value)
                    }
                }
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                .fill(Color.white.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
        .opacity(isEnabled ? 1.0 : 0.36)
        .animation(.easeOut(duration: 0.12), value: selection)
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

private struct DarkroomSegmentedOptionButton: View {
    let title: String
    let isSelected: Bool
    let compact: Bool
    let isDisabled: Bool
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    var body: some View {
        let effectiveEnabled = isEnabled && !isDisabled
        let fillColor: Color = isSelected
            ? Color.white.opacity(0.16)
            : (isHovered && effectiveEnabled ? Color.white.opacity(0.07) : Color.clear)
        let borderColor: Color = isSelected ? Color.white.opacity(0.30) : Color.clear
        let textColor: Color = isSelected
            ? Color.white.opacity(0.96)
            : (isDisabled ? Darkroom.tertiary.opacity(0.65) : Darkroom.secondary)

        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: compact ? 10.5 : 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, compact ? 7 : 10)
                .padding(.vertical, compact ? 3 : 4.5)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl - 1.5)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl - 1.5)
                        .strokeBorder(borderColor, lineWidth: 0.8)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 4. DarkroomTogglePill (Compact Toolbar Toggle Pill)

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
            ? activeTint.opacity(isHovered && isEnabled ? 0.20 : 0.14)
            : Color.white.opacity(isHovered && isEnabled ? 0.10 : 0.05)
        let borderColor: Color = isOn
            ? activeTint.opacity(isHovered && isEnabled ? 0.54 : 0.40)
            : Color.white.opacity(isHovered && isEnabled ? 0.20 : 0.11)
        let labelColor: Color = isOn ? Color.white.opacity(0.96) : Darkroom.text
        let iconColor: Color = isOn ? activeTint : Darkroom.secondary
        let isIconOnly = (title == nil || title?.isEmpty == true)

        Button(action: action) {
            HStack(spacing: isIconOnly ? 3 : 4) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.72)
                        .frame(width: 9, height: 9)
                } else {
                    ZStack {
                        if isOn {
                            Circle()
                                .fill(activeTint)
                        } else {
                            Circle()
                                .strokeBorder(Color.white.opacity(0.24), lineWidth: 1.0)
                        }
                    }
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
            .padding(.horizontal, isIconOnly ? (compact ? 5.5 : 7.5) : (compact ? 6.5 : 9.5))
            .padding(.vertical, compact ? 4 : 5.5)
            .frame(minHeight: compact ? 22 : 26)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

// MARK: - 5. DarkroomSoloButton (Amber/Gold Solo Toggle)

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
        let fillColor: Color = isSoloed
            ? Darkroom.amber.opacity(isHovered && isEnabled ? 0.26 : 0.20)
            : Color.white.opacity(isHovered && isEnabled ? 0.10 : 0.045)
        let borderColor: Color = isSoloed
            ? Darkroom.amber.opacity(isHovered && isEnabled ? 0.78 : 0.62)
            : Color.white.opacity(isHovered && isEnabled ? 0.20 : 0.11)
        let textColor: Color = isSoloed ? Darkroom.amber : Darkroom.secondary

        Button(action: action) {
            Text("S")
                .font(.system(size: compact ? 10.5 : 11.5, weight: .bold, design: .monospaced))
                .foregroundStyle(textColor)
                .frame(minWidth: compact ? 22 : 26, minHeight: compact ? 22 : 26)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .strokeBorder(borderColor, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.36)
        .onHover { isHovered = $0 }
        .modifier(OptionalHelpModifier(text: helpText))
    }
}
