import AppKit
import Carbon.HIToolbox
import GlintCore

enum GlobalHotKeyStatus: Equatable {
    case disabled
    case active
    case failed(OSStatus)
}

/// Registers one system-wide shortcut through Carbon HotKeys. Unlike key event monitors,
/// this needs no Accessibility permission and consumes no input-monitoring callback while idle.
final class GlobalHotKeyController: @unchecked Sendable {
    private static let hotKeySignature = OSType(0x474C4E54) // 'GLNT'
    private static let hotKeyID = UInt32(1)

    private let lock = NSLock()
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var desiredShortcut: GlobalKeyboardShortcut?
    private var currentStatus: GlobalHotKeyStatus
    private var isSuspended = false

    var onTrigger: (@MainActor () -> Void)?

    init() {
        currentStatus = .disabled
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let parameterStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard parameterStatus == noErr,
                      hotKeyID.signature == GlobalHotKeyController.hotKeySignature,
                      hotKeyID.id == GlobalHotKeyController.hotKeyID else {
                    return OSStatus(eventNotHandledErr)
                }
                let controller = Unmanaged<GlobalHotKeyController>.fromOpaque(userData).takeUnretainedValue()
                let trigger = controller.onTrigger
                if Thread.isMainThread {
                    MainActor.assumeIsolated { trigger?() }
                } else {
                    Task { @MainActor in trigger?() }
                }
                return noErr
            },
            1,
            &eventType,
            selfPointer,
            &eventHandlerRef
        )
        if installStatus != noErr {
            currentStatus = .failed(installStatus)
        }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let eventHandlerRef { RemoveEventHandler(eventHandlerRef) }
    }

    var status: GlobalHotKeyStatus {
        lock.withLock { currentStatus }
    }

    func update(_ shortcut: GlobalKeyboardShortcut?) {
        let newShortcut = shortcut?.isValid == true ? shortcut : nil
        lock.lock()
        defer { lock.unlock() }
        guard newShortcut != desiredShortcut else {
            if let newShortcut, eventHandlerRef != nil, !isSuspended, case .failed = currentStatus {
                registerLocked(newShortcut)
            }
            return
        }
        unregisterLocked()
        desiredShortcut = newShortcut

        guard let shortcutToRegister = newShortcut else {
            if eventHandlerRef != nil { currentStatus = .disabled }
            return
        }
        guard eventHandlerRef != nil, !isSuspended else { return }
        registerLocked(shortcutToRegister)
    }

    /// The recorder must see the app's own currently registered key equivalent. Carbon hotkeys
    /// are routed before local key monitors, so recording briefly unregisters only this app's hotkey.
    func setSuspended(_ suspended: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard suspended != isSuspended else { return }
        isSuspended = suspended
        if suspended {
            unregisterLocked()
        } else if let desiredShortcut, eventHandlerRef != nil {
            registerLocked(desiredShortcut)
        }
    }

    private func unregisterLocked() {
        if let existingRef = hotKeyRef {
            UnregisterEventHotKey(existingRef)
            hotKeyRef = nil
        }
    }

    private func registerLocked(_ shortcut: GlobalKeyboardShortcut) {
        // Exclusive registration keeps one chord from firing both SamplePanel and another
        // application; if that is impossible, Carbon reports the conflict instead of guessing.
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyID)
        let registrationStatus = RegisterEventHotKey(
            UInt32(shortcut.keyCode),
            carbonModifierMask(for: shortcut.modifiers),
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),
            &ref
        )
        if registrationStatus == noErr {
            hotKeyRef = ref
            currentStatus = .active
        } else {
            currentStatus = .failed(registrationStatus)
        }
    }

    private func carbonModifierMask(for modifiers: KeyboardShortcutModifiers) -> UInt32 {
        var mask = 0
        if modifiers.contains(.command) { mask |= cmdKey }
        if modifiers.contains(.option) { mask |= optionKey }
        if modifiers.contains(.control) { mask |= controlKey }
        if modifiers.contains(.shift) { mask |= shiftKey }
        return UInt32(mask)
    }
}
