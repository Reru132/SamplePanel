import AppKit
import GlintCore
import SwiftUI

struct KeyboardShortcutRecorder: NSViewRepresentable {
    var shortcut: GlobalKeyboardShortcut?
    var onCapture: (GlobalKeyboardShortcut?) -> Void
    var onRecordingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ShortcutCaptureView {
        let view = ShortcutCaptureView()
        view.shortcut = shortcut
        view.onCapture = onCapture
        view.onRecordingChanged = onRecordingChanged
        return view
    }

    func updateNSView(_ nsView: ShortcutCaptureView, context: Context) {
        nsView.shortcut = shortcut
        nsView.onCapture = onCapture
        nsView.onRecordingChanged = onRecordingChanged
        nsView.needsDisplay = true
    }
}

final class ShortcutCaptureView: NSView {
    var shortcut: GlobalKeyboardShortcut?
    var onCapture: ((GlobalKeyboardShortcut?) -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?

    private var isRecording = false
    private var keyMonitor: Any?

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 158, height: 24) }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }

    override func accessibilityLabel() -> String? {
        if isRecording { return "Recording global keyboard shortcut" }
        if let shortcut { return "Global keyboard shortcut, \(shortcut.displayString)" }
        return "Set global keyboard shortcut"
    }

    override func accessibilityPerformPress() -> Bool {
        beginRecording()
        return true
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        if isRecording { onRecordingChanged?(false) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    override func mouseDown(with event: NSEvent) {
        beginRecording()
    }

    override func keyDown(with event: NSEvent) {
        if isRecording {
            handleCapturedKeyDown(event)
            return
        }
        let modifiers = Self.shortcutModifiers(from: event.modifierFlags)
        if modifiers.containsActivationModifier {
            beginRecording()
            handleCapturedKeyDown(event)
            return
        }
        if modifiers.isEmpty, [36, 49, 76].contains(event.keyCode) {
            beginRecording()
            return
        }
        super.keyDown(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { endRecording() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func resignFirstResponder() -> Bool {
        endRecording()
        return super.resignFirstResponder()
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        let focused = window?.firstResponder == self
        (isRecording || focused ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.lineWidth = isRecording ? 1.5 : (focused ? 2 : 1)
        path.stroke()

        let title = isRecording ? "Press shortcut…" : (shortcut?.displayString ?? "Click to Set")
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: shortcut == nil && !isRecording ? .regular : .medium),
            .foregroundColor: shortcut == nil && !isRecording ? NSColor.secondaryLabelColor : NSColor.labelColor
        ]
        let size = (title as NSString).size(withAttributes: attributes)
        let point = NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2 - 1)
        (title as NSString).draw(at: point, withAttributes: attributes)
    }

    private func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        window?.makeFirstResponder(self)
        onRecordingChanged?(true)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isRecording else { return event }
            self.handleCapturedKeyDown(event)
            return nil
        }
        needsDisplay = true
    }

    private func endRecording() {
        guard isRecording else { return }
        isRecording = false
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        onRecordingChanged?(false)
        needsDisplay = true
    }

    private func handleCapturedKeyDown(_ event: NSEvent) {
        if event.keyCode == 53 { // Escape always cancels recording.
            endRecording()
            return
        }
        let modifiers = Self.shortcutModifiers(from: event.modifierFlags)
        if event.keyCode == 51, modifiers.isEmpty { // Delete clears without requiring the small button.
            onCapture?(nil)
            endRecording()
            return
        }
        guard modifiers.containsActivationModifier else { return }
        let keyName = GlobalKeyboardShortcut.keyName(
            keyCode: event.keyCode,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers
        )
        guard let captured = GlobalKeyboardShortcut(keyCode: event.keyCode, modifiers: modifiers, keyName: keyName) else { return }
        onCapture?(captured)
        endRecording()
    }

    private static func shortcutModifiers(from flags: NSEvent.ModifierFlags) -> KeyboardShortcutModifiers {
        var modifiers: KeyboardShortcutModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }
}
