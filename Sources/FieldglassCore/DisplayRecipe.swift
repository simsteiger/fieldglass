import Foundation

/// Serializable, human-readable display recipe (`.fieldglass.json`) for 100% deterministic
/// figure reproduction across FOVs, conditions (Control vs Treated), and CLI batch exports.
public struct DisplayRecipeChannel: Codable, Sendable, Equatable {
    public let index: Int
    public let wavelengthNm: Int?
    public let label: String
    public let blackPoint: UInt16
    public let whitePoint: UInt16
    public let gamma: Float
    public let tint: ChannelTint
    public let lut: ChannelLUT
    public let isVisible: Bool
    public let customLUTName: String?
    public let customLUTPath: String?

    public init(
        index: Int,
        wavelengthNm: Int?,
        label: String,
        blackPoint: UInt16,
        whitePoint: UInt16,
        gamma: Float,
        tint: ChannelTint,
        lut: ChannelLUT,
        isVisible: Bool,
        customLUTName: String? = nil,
        customLUTPath: String? = nil
    ) {
        self.index = index
        self.wavelengthNm = wavelengthNm
        self.label = label
        self.blackPoint = blackPoint
        self.whitePoint = whitePoint
        self.gamma = gamma
        self.tint = tint
        self.lut = lut
        self.isVisible = isVisible
        self.customLUTName = customLUTName
        self.customLUTPath = customLUTPath
    }

    public init(from channel: LoadedChannel) {
        self.index = channel.index
        self.wavelengthNm = channel.wavelengthNm
        self.label = channel.label
        self.blackPoint = channel.display.blackPoint
        self.whitePoint = channel.display.whitePoint
        self.gamma = channel.display.gamma
        self.tint = channel.display.tint
        self.lut = channel.display.lut
        self.isVisible = channel.display.isVisible
        self.customLUTName = channel.display.customLUTName
        self.customLUTPath = channel.display.customLUTPath
    }

    public var displaySettings: ChannelDisplaySettings {
        ChannelDisplaySettings(
            blackPoint: blackPoint,
            whitePoint: whitePoint,
            gamma: gamma,
            tint: tint,
            lut: lut,
            isVisible: isVisible,
            customLUTName: customLUTName,
            customLUTPath: customLUTPath
        )
    }
}

public struct DisplayRecipe: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let createdAt: String
    public let sourceTitle: String?
    public let showScaleBar: Bool
    public let showMasks: Bool
    public let showClipOverlay: Bool
    public let channels: [DisplayRecipeChannel]

    public init(
        schemaVersion: Int = 1,
        createdAt: String = ISO8601DateFormatter().string(from: Date()),
        sourceTitle: String? = nil,
        showScaleBar: Bool = true,
        showMasks: Bool = true,
        showClipOverlay: Bool = false,
        channels: [DisplayRecipeChannel]
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.sourceTitle = sourceTitle
        self.showScaleBar = showScaleBar
        self.showMasks = showMasks
        self.showClipOverlay = showClipOverlay
        self.channels = channels
    }

    public static func capture(
        from bundle: ChannelBundle,
        showScaleBar: Bool = true,
        showMasks: Bool = true,
        showClipOverlay: Bool = false
    ) -> DisplayRecipe {
        DisplayRecipe(
            sourceTitle: bundle.title,
            showScaleBar: showScaleBar,
            showMasks: showMasks,
            showClipOverlay: showClipOverlay,
            channels: bundle.channels.map(DisplayRecipeChannel.init(from:))
        )
    }

    /// Applies recipe channel settings to `bundle`, matching by exact wavelength first and falling back
    /// to label or channel index when either side lacks wavelength metadata (never overwriting a channel
    /// whose known `wavelengthNm` disagrees with the recipe channel's known `wavelengthNm`).
    public func applied(to bundle: ChannelBundle) -> ChannelBundle {
        var out = bundle
        for i in out.channels.indices {
            if let match = matchChannel(for: out.channels[i]) {
                out.channels[i].display = match.displaySettings
            }
        }
        return out
    }

    private func matchChannel(for channel: LoadedChannel) -> DisplayRecipeChannel? {
        if let nm = channel.wavelengthNm,
           let byNm = channels.first(where: { $0.wavelengthNm == nm }) {
            return byNm
        }
        if !channel.label.isEmpty,
           let byLabel = channels.first(where: {
               (channel.wavelengthNm == nil || $0.wavelengthNm == nil)
                   && !$0.label.isEmpty && $0.label == channel.label
           }) {
            return byLabel
        }
        if let byIndex = channels.first(where: {
            $0.index == channel.index && (channel.wavelengthNm == nil || $0.wavelengthNm == nil)
        }) {
            return byIndex
        }
        if channels.indices.contains(channel.index) {
            let candidate = channels[channel.index]
            if channel.wavelengthNm == nil || candidate.wavelengthNm == nil {
                return candidate
            }
        }
        return nil
    }

    /// Merges `newer.channels` into `self.channels` by `wavelengthNm` (or `label` when `wavelengthNm == nil`),
    /// preserving existing entries for wavelengths absent in `newer` so visiting a 2-channel image
    /// never discards locked contrast settings for channels 3 & 4.
    public func merging(with newer: DisplayRecipe) -> DisplayRecipe {
        var merged = channels
        for incoming in newer.channels {
            let matchIndex: Int?
            if let nm = incoming.wavelengthNm {
                matchIndex = merged.firstIndex { $0.wavelengthNm == nm }
            } else if !incoming.label.isEmpty {
                matchIndex = merged.firstIndex { $0.wavelengthNm == nil && $0.label == incoming.label }
            } else {
                matchIndex = merged.firstIndex { $0.wavelengthNm == nil && $0.index == incoming.index }
            }
            if let idx = matchIndex {
                merged[idx] = incoming
            } else {
                merged.append(incoming)
            }
        }
        return DisplayRecipe(
            schemaVersion: max(schemaVersion, newer.schemaVersion),
            createdAt: newer.createdAt,
            sourceTitle: newer.sourceTitle ?? sourceTitle,
            showScaleBar: newer.showScaleBar,
            showMasks: newer.showMasks,
            showClipOverlay: newer.showClipOverlay,
            channels: merged
        )
    }

    public func encodeJSON() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(self)
    }

    public func save(to url: URL) throws {
        let data = try encodeJSON()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public static func load(from url: URL) throws -> DisplayRecipe {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(DisplayRecipe.self, from: data)
    }
}
