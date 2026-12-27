import AppKit
import Carbon.HIToolbox

/// System-wide hotkey via Carbon `RegisterEventHotKey`: works from any app (Finder included)
/// and needs no Accessibility permission, unlike a global NSEvent monitor.
@MainActor
final class GlobalHotKey {
    private static let signature: OSType = 0x4647_4C53 // 'FGLS'
    private static var handlers: [UInt32: @MainActor () -> Void] = [:]
    private static var eventHandlerInstalled = false
    private static var nextID: UInt32 = 1

    private var hotKeyRef: EventHotKeyRef?
    private let id: UInt32

    init?(keyCode: UInt32, carbonModifiers: UInt32, action: @escaping @MainActor () -> Void) {
        Self.installEventHandlerIfNeeded()
        id = Self.nextID
        Self.nextID += 1
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(keyCode, carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return nil }
        hotKeyRef = ref
        Self.handlers[id] = action
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        Self.handlers[id] = nil
    }

    private static func installEventHandlerIfNeeded() {
        guard !eventHandlerInstalled else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let err = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard err == noErr, hotKeyID.signature == GlobalHotKey.signature else { return OSStatus(eventNotHandledErr) }
            let id = hotKeyID.id
            // Carbon delivers application-target events on the main thread.
            MainActor.assumeIsolated { GlobalHotKey.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
        eventHandlerInstalled = status == noErr
    }
}

/// Optional system-wide QuickView shortcut. Defaults to `.off`: Fieldglass never grabs a global key
/// unless the user opts in from the menu bar (Option-Space is deliberately absent: it belongs to Alfred).
enum QuickViewHotKeyPreset: String, CaseIterable {
    case off
    case controlSpace
    case optionQ
    case controlOptionSpace

    static let defaultsKey = "quickViewHotKeyPreset"

    static var stored: QuickViewHotKeyPreset {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(QuickViewHotKeyPreset.init(rawValue:)) ?? .off }
        set {
            let old = stored
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            if old != newValue {
                if Thread.isMainThread {
                    NotificationCenter.default.post(name: .fieldglassHotKeyDidChange, object: nil)
                } else {
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: .fieldglassHotKeyDidChange, object: nil)
                    }
                }
            }
        }
    }

    var title: String {
        switch self {
        case .off: return "Off (No Global Hotkey)"
        case .controlSpace: return "⌃ Space (Control-Space)"
        case .optionQ: return "⌥Q (Option-Q)"
        case .controlOptionSpace: return "⌃⌥ Space (Control-Option-Space)"
        }
    }

    /// Carbon key code + modifier mask, or nil for `.off`.
    var carbonBinding: (keyCode: UInt32, modifiers: UInt32)? {
        switch self {
        case .off: return nil
        case .controlSpace: return (UInt32(kVK_Space), UInt32(controlKey))
        case .optionQ: return (UInt32(kVK_ANSI_Q), UInt32(optionKey))
        case .controlOptionSpace: return (UInt32(kVK_Space), UInt32(controlKey | optionKey))
        }
    }

    /// Registers this preset. Returns nil for `.off` or when another app already owns the shortcut.
    @MainActor
    func register(_ action: @escaping @MainActor () -> Void) -> GlobalHotKey? {
        guard let binding = carbonBinding else { return nil }
        return GlobalHotKey(keyCode: binding.keyCode, carbonModifiers: binding.modifiers, action: action)
    }
}
