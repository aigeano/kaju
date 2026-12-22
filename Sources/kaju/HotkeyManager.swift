// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Carbon
import KajuCore

/// System-wide hotkeys through Carbon's RegisterEventHotKey, which needs no
/// Accessibility permission. Each hotkey has its own id and action.
final class HotkeyManager {
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var actions: [UInt32: () -> Void] = [:]
    private var handlerRef: EventHandlerRef?

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            guard let user, let event else { return noErr }
            var id = EventHotKeyID()
            let got = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard got == noErr else { return noErr }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(user).takeUnretainedValue()
            DispatchQueue.main.async { manager.actions[id.id]?() }
            return noErr
        }, 1, &spec, me, &handlerRef)
    }

    /// Release every hotkey, so new ones can take any combination (two shortcuts swapped
    /// on reload would otherwise collide with each other's old binding).
    func unregisterAll() {
        refs.values.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
    }

    /// Register a hotkey under `id`, replacing any earlier one with that id;
    /// returns false if it is invalid or held by another app.
    func register(_ hotkey: Hotkey, id: UInt32, action: @escaping () -> Void) -> Bool {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        actions[id] = action
        guard let code = hotkey.keyCode else { return false }
        var mods: UInt32 = 0
        if hotkey.modifiers.contains(.cmd) { mods |= UInt32(cmdKey) }
        if hotkey.modifiers.contains(.ctrl) { mods |= UInt32(controlKey) }
        if hotkey.modifiers.contains(.opt) { mods |= UInt32(optionKey) }
        if hotkey.modifiers.contains(.shift) { mods |= UInt32(shiftKey) }
        var ref: EventHotKeyRef?
        let hid = EventHotKeyID(signature: OSType(0x6B616A75), id: id)  // 'kaju'
        guard RegisterEventHotKey(code, mods, hid, GetApplicationEventTarget(), 0, &ref) == noErr, let ref else { return false }
        refs[id] = ref
        return true
    }
}
