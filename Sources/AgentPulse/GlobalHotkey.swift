/// GlobalHotkey.swift
///
/// A system-wide shortcut through Carbon's RegisterEventHotKey. macOS tells
/// the app only about this one shortcut, so no permission is needed, unlike
/// watching every key press with an NSEvent global monitor.

import AppKit
import Carbon.HIToolbox

@MainActor
final class GlobalHotkey {
    private let character: Character
    private let modifiers: Int
    private let action: @MainActor () -> Void
    private var hotKey: EventHotKeyRef?

    /// `modifiers` uses Carbon's flags, such as `controlKey | optionKey`.
    init(_ character: Character, modifiers: Int, action: @escaping @MainActor () -> Void) {
        self.character = character
        self.modifiers = modifiers
        self.action = action

        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // Never removed: the hotkey lives as long as the app.
        InstallEventHandler(GetEventDispatcherTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                Unmanaged<GlobalHotkey>.fromOpaque(context).takeUnretainedValue().action()
            }
            return noErr
        }, 1, &pressed, Unmanaged.passRetained(self).toOpaque(), nil)

        register()
        // Hotkeys are tied to a physical key, and "a" moves between layouts.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.register() }
        }
    }

    private func register() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        let id = EventHotKeyID(signature: 0x4147_504C /* AGPL */, id: 1)
        let status = RegisterEventHotKey(
            UInt32(Self.keyCode(for: character) ?? kVK_ANSI_A), UInt32(modifiers), id, GetEventDispatcherTarget(), 0, &hotKey)
        if status != noErr { NSLog("AgentPulse: couldn't register the global hotkey (%d)", status) }
    }

    /// The key that types `character` in the current keyboard layout. Nil for
    /// layouts without it, such as Cyrillic.
    static func keyCode(for character: Character) -> Int? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer -> Int? in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            return (0..<128).first { code in
                var deadKeys: UInt32 = 0
                var length = 0
                var typed = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, typed.count, &length, &typed)
                return status == noErr && String(utf16CodeUnits: typed, count: length) == String(character)
            }
        }
    }
}
