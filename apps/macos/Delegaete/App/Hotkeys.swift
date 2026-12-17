import Carbon
import Domain
import Foundation

@MainActor
final class Hotkeys {
    enum Action: UInt32, CaseIterable, Identifiable {
        case ask = 1, screenshot, cancel
        var id: UInt32 { rawValue }
        var title: String {
            switch self {
            case .ask: "Ask Latest Remote Turn"
            case .screenshot: "Capture Full Display"
            case .cancel: "Cancel Generation"
            }
        }
        var defaultLetter: String {
            switch self {
            case .ask: "A"
            case .screenshot: "S"
            case .cancel: "K"
            }
        }
    }

    private static let signature: OSType = 0x444C4754
    private var handler: EventHandlerRef?
    private var registrations: [Action: EventHotKeyRef] = [:]
    var callback: ((Action) -> Void)?

    func letter(_ action: Action) -> String {
        UserDefaults.standard.string(forKey: preference(action)) ?? action.defaultLetter
    }

    func registerSaved() throws {
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &key)
                guard status == noErr, key.signature == 0x444C4754, let action = Action(rawValue: key.id)
                else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated {
                    Unmanaged<Hotkeys>.fromOpaque(context).takeUnretainedValue().callback?(action)
                }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard result == noErr else { throw ServiceError("hotkeys_unavailable", "macOS could not register the shortcut handler.") }
        }
        var firstError: Error?
        for action in Action.allCases where registrations[action] == nil {
            do { try bind(action, letter: letter(action)) }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    func bind(_ action: Action, letter value: String) throws {
        let letter = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let code = Self.keycodes[letter] else { throw ServiceError("invalid_hotkey", "Choose one letter from A to Z.") }
        if letter == self.letter(action), registrations[action] != nil { return }
        guard !Action.allCases.contains(where: { $0 != action && self.letter($0) == letter }) else {
            throw ServiceError("hotkey_collision", "This shortcut is already assigned in Delegaete.")
        }
        var registration: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        let result = RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey | cmdKey), id,
                                         GetApplicationEventTarget(), 0, &registration)
        guard result == noErr, let registration else {
            throw ServiceError("hotkey_collision", "The shortcut ⌃⌥⌘\(letter) is unavailable.")
        }
        if let old = registrations.updateValue(registration, forKey: action) { UnregisterEventHotKey(old) }
        UserDefaults.standard.set(letter, forKey: preference(action))
    }

    func release() {
        for key in registrations.values { UnregisterEventHotKey(key) }
        registrations.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    private func preference(_ action: Action) -> String { "hotkey.\(action.rawValue)" }

    private static let keycodes = [
        "A": kVK_ANSI_A, "B": kVK_ANSI_B, "C": kVK_ANSI_C, "D": kVK_ANSI_D, "E": kVK_ANSI_E,
        "F": kVK_ANSI_F, "G": kVK_ANSI_G, "H": kVK_ANSI_H, "I": kVK_ANSI_I, "J": kVK_ANSI_J,
        "K": kVK_ANSI_K, "L": kVK_ANSI_L, "M": kVK_ANSI_M, "N": kVK_ANSI_N, "O": kVK_ANSI_O,
        "P": kVK_ANSI_P, "Q": kVK_ANSI_Q, "R": kVK_ANSI_R, "S": kVK_ANSI_S, "T": kVK_ANSI_T,
        "U": kVK_ANSI_U, "V": kVK_ANSI_V, "W": kVK_ANSI_W, "X": kVK_ANSI_X, "Y": kVK_ANSI_Y,
        "Z": kVK_ANSI_Z,
    ]
}
