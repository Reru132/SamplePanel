import Testing
import Foundation
import CoreGraphics
@testable import GlintCore

@Suite("Panel Geometry, Visibility State Machine & Persistence Tests")
struct PanelGeometryAndStateTests {
    @Test("Panel centers on cursor and clamps gracefully at all screen edges and multi-monitor coordinates")
    func cursorCenteredClamping() {
        let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let size = CGSize(width: 760, height: 500)

        // Center of screen -> exact centering
        let centered = PanelGeometry.centeredFrame(around: CGPoint(x: 720, y: 460), panelSize: size, visibleFrame: screen, margin: 12)
        #expect(abs(centered.midX - 720) <= 1)
        #expect(abs(centered.midY - 460) <= 1)

        // Top-left corner -> clamped inside margin
        let topLeft = PanelGeometry.centeredFrame(around: CGPoint(x: 5, y: 895), panelSize: size, visibleFrame: screen, margin: 12)
        #expect(topLeft.minX == 12)
        #expect(topLeft.maxY == screen.maxY - 12)

        // Bottom-right corner -> clamped inside margin
        let bottomRight = PanelGeometry.centeredFrame(around: CGPoint(x: 1435, y: 30), panelSize: size, visibleFrame: screen, margin: 12)
        #expect(bottomRight.maxX == screen.maxX - 12)
        #expect(bottomRight.minY == screen.minY + 12)

        // Negative-coordinate secondary monitor to the left of primary display
        let leftMonitor = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let onLeft = PanelGeometry.centeredFrame(around: CGPoint(x: -1910, y: 500), panelSize: size, visibleFrame: leftMonitor, margin: 12)
        #expect(onLeft.minX == -1908)
        #expect(onLeft.maxX <= leftMonitor.maxX - 12)
    }

    @Test("Screen-center mode centers on active display visibleFrame regardless of cursor location")
    func screenCenterPositionMode() {
        let primary = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let size = CGSize(width: 760, height: 500)

        // Cursor in far bottom-right corner -> panel still centers cleanly in primary visibleFrame
        let primaryCentered = PanelGeometry.frame(
            mode: .screenCenter,
            cursor: CGPoint(x: 1430, y: 30),
            panelSize: size,
            visibleFrame: primary,
            margin: 12
        )
        #expect(abs(primaryCentered.midX - primary.midX) <= 1)
        #expect(abs(primaryCentered.midY - primary.midY) <= 1)

        // Secondary display on the left (negative coordinates) -> centers in secondary display's visibleFrame
        let secondary = CGRect(x: -1920, y: 40, width: 1920, height: 1040)
        let secondaryCentered = PanelGeometry.frame(
            mode: .screenCenter,
            cursor: CGPoint(x: -1850, y: 90),
            panelSize: size,
            visibleFrame: secondary,
            margin: 12
        )
        #expect(abs(secondaryCentered.midX - secondary.midX) <= 1)
        #expect(abs(secondaryCentered.midY - secondary.midY) <= 1)

        // Cursor-centered mode still centers on cursor
        let cursorFrame = PanelGeometry.frame(
            mode: .cursorCentered,
            cursor: CGPoint(x: 500, y: 400),
            panelSize: size,
            visibleFrame: primary,
            margin: 12
        )
        #expect(abs(cursorFrame.midX - 500) <= 1)
        #expect(abs(cursorFrame.midY - 400) <= 1)
    }

    @Test("Physical screen centering is independent of menu bar and Dock work-area asymmetry")
    func centersOnFullDisplay() {
        let display = CGRect(x: 0, y: 0, width: 1470, height: 956)
        for visible in [CGRect(x: 0, y: 0, width: 1470, height: 923), CGRect(x: 60, y: 64, width: 1410, height: 859)] {
            let f = PanelGeometry.frame(mode: .screenCenter, cursor: .zero, panelSize: PanelGeometry.fittedSize(visibleFrame: visible),
                                        visibleFrame: visible, screenFrame: display, backingScale: 2)
            #expect(f == CGRect(x: 335, y: 228, width: 800, height: 500))
            #expect(visible.insetBy(dx: 12, dy: 12).contains(f))
        }
    }

    @Test("Fixed panel fitting handles small work areas and rejects legacy oversized dimensions")
    func fixedSizeFitsCurrentDisplay() {
        #expect(PanelGeometry.fittedSize(visibleFrame: CGRect(x: 0, y: 0, width: 3440, height: 1400)) == CGSize(width: 800, height: 500))
        for screen in [CGRect(x: 0, y: 0, width: 600, height: 400), CGRect(x: -1400, y: -900, width: 120, height: 80)] {
            let size = PanelGeometry.fittedSize(visibleFrame: screen)
            #expect(size.width == screen.width - 24)
            #expect(size.height == screen.height - 24)
            let f = PanelGeometry.frame(mode: .screenCenter, cursor: .zero, panelSize: CGSize(width: 8000, height: 6000), visibleFrame: screen)
            #expect(screen.insetBy(dx: 12, dy: 12).contains(f))
        }
    }

    @Test("Placement stays in point space and aligns origins at 1x and 2x on negative-coordinate displays")
    func pixelAlignmentAndSecondaryDisplays() {
        for scale in [1.0, 2.0] {
            let display = CGRect(x: -1471, y: -957, width: 1471, height: 957)
            let visible = CGRect(x: -1471, y: -925, width: 1471, height: 925)
            let f = PanelGeometry.frame(mode: .screenCenter, cursor: .zero, panelSize: PanelGeometry.preferredSize,
                                        visibleFrame: visible, screenFrame: display, backingScale: scale)
            #expect(abs(f.midX - display.midX) <= 0.5 / scale)
            #expect(abs(f.midY - display.midY) <= 0.5 / scale)
            #expect((f.minX * scale).rounded() == f.minX * scale)
            #expect((f.minY * scale).rounded() == f.minY * scale)
            let cursor = CGPoint(x: -1000.5, y: -600.5)
            let c = PanelGeometry.frame(mode: .cursorCentered, cursor: cursor, panelSize: PanelGeometry.preferredSize,
                                        visibleFrame: visible, screenFrame: display, backingScale: scale)
            #expect(abs(c.midX - cursor.x) <= 0.5 / scale)
            #expect(abs(c.midY - cursor.y) <= 0.5 / scale)
        }
    }

    @Test("AppSettings defaults to screenCenter and decodes legacy settings JSON without panelPositionMode")
    func settingsPositionModeDefaultAndPersistence() throws {
        let defaultSettings = AppSettings()
        #expect(defaultSettings.panelPositionMode == .screenCenter)

        // Simulate legacy v0.1.0 settings.json lacking panelPositionMode
        let legacyJSON = """
        {
          "activationMode": "allowlist",
          "allowedApps": [{"bundleIdentifier": "com.cockos.reaper", "displayName": "REAPER"}],
          "launchAtLogin": false,
          "libraries": []
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.panelPositionMode == .screenCenter)
        #expect(decodedLegacy.allowedApps.count == 1)

        // Persistence round-trip for cursorCentered
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("glint_pos_settings_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let store1 = SettingsStore(storageURL: tmpURL)
        #expect(store1.settings.panelPositionMode == .screenCenter)
        store1.update { $0.panelPositionMode = .cursorCentered }
        let store2 = SettingsStore(storageURL: tmpURL)
        #expect(store2.settings.panelPositionMode == .cursorCentered)
    }

    @Test("Global hotkey settings validate physical keys, render standard symbols, and persist without breaking legacy settings")
    func globalHotKeySettingsValidationAndPersistence() throws {
        let shortcut = try #require(GlobalKeyboardShortcut(
            keyCode: 49,
            modifiers: [.control, .option, .shift, .command],
            keyName: GlobalKeyboardShortcut.keyName(keyCode: 49, charactersIgnoringModifiers: " ")
        ))
        #expect(shortcut.displayString == "⌃⌥⇧⌘Space")
        #expect(shortcut.isValid)

        #expect(GlobalKeyboardShortcut(keyCode: 49, modifiers: [.shift], keyName: "Space") == nil)
        #expect(GlobalKeyboardShortcut(keyCode: 49, modifiers: KeyboardShortcutModifiers(rawValue: 17), keyName: "Space") == nil)
        #expect(GlobalKeyboardShortcut(keyCode: 55, modifiers: [.command], keyName: "⌘") == nil)
        #expect(GlobalKeyboardShortcut(keyCode: 0, modifiers: [.command], keyName: "A") != nil)
        #expect(GlobalKeyboardShortcut.keyName(keyCode: 126, charactersIgnoringModifiers: "\u{F700}") == "↑")
        #expect(GlobalKeyboardShortcut.keyName(keyCode: 0, charactersIgnoringModifiers: "a") == "A")

        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("glint_hotkey_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let store1 = SettingsStore(storageURL: tmpURL)
        #expect(store1.settings.globalHotKey == nil)
        store1.update { $0.globalHotKey = shortcut }
        let store2 = SettingsStore(storageURL: tmpURL)
        #expect(store2.settings.globalHotKey == shortcut)

        let persisted = try #require(String(data: Data(contentsOf: tmpURL), encoding: .utf8))
        #expect(persisted.contains("\"globalHotKey\""))
        #expect(persisted.contains("\"modifiers\" : 15"))

        let invalidJSON = """
        {
          "activationMode": "allowlist",
          "allowedApps": [{"bundleIdentifier": "com.cockos.reaper", "displayName": "REAPER"}],
          "libraries": [],
          "globalHotKey": {"keyCode": 55, "modifiers": 1, "keyName": "⌘"}
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(invalidJSON.utf8))
        #expect(decoded.globalHotKey == nil)
        #expect(decoded.allowedApps.count == 1)
    }

    @Test("PanelStateMachine enforces tap gating, drag hide, drop finalization, and cancel restore")
    func panelStateMachineTransitions() {
        let sm = PanelStateMachine()
        #expect(sm.state == .hidden)

        // Unlisted app -> remains hidden
        #expect(sm.handleFourFingerTap(appAllowed: false) == .none)
        #expect(sm.state == .hidden)

        // Allowed app -> opens
        #expect(sm.handleFourFingerTap(appAllowed: true) == .showImmediately)
        #expect(sm.state == .visible)

        // Drag begins -> immediate hide (no animation)
        #expect(sm.handleDragBegan() == .hideImmediatelyForDrag)
        #expect(sm.state == .hiddenForDrag)

        // Stray 4-finger tap or dismiss mid-drag does not corrupt dragging session
        #expect(sm.handleFourFingerTap(appAllowed: true) == .none)
        #expect(sm.handleDismissRequest() == .none)
        #expect(sm.state == .hiddenForDrag)

        // Drag cancelled -> restores immediately to visible
        #expect(sm.handleDragEnded(succeeded: false) == .restoreImmediatelyAfterCancelledDrag)
        #expect(sm.state == .visible)

        // Drag again and succeed -> finalizes hidden
        #expect(sm.handleDragBegan() == .hideImmediatelyForDrag)
        #expect(sm.handleDragEnded(succeeded: true) == .finalizeHideAfterDrag)
        #expect(sm.state == .hidden)

        // Open and close via second 4-finger tap (even if appAllowed flipped false while open!)
        #expect(sm.handleFourFingerTap(appAllowed: true) == .showImmediately)
        #expect(sm.handleFourFingerTap(appAllowed: false) == .hideImmediately)
        #expect(sm.state == .hidden)
    }

    @Test("Space changes dismiss once, suppress cross-Space drag restoration, and do not delay explicit invocation")
    func spaceChangeTransitions() {
        let panel = PanelStateMachine()
        #expect(panel.handleManualToggle() == .showImmediately)
        #expect(panel.handleActiveSpaceChange() == .hideImmediately)
        #expect(panel.state == .hidden)
        #expect(panel.handleActiveSpaceChange() == .none)
        #expect(panel.handleFourFingerTap(appAllowed: false) == .none)
        #expect(panel.handleFourFingerTap(appAllowed: true) == .showImmediately)
        #expect(panel.handleDragBegan() == .hideImmediatelyForDrag)
        #expect(panel.handleActiveSpaceChange() == .none)
        #expect(panel.state == .hiddenForDrag)
        #expect(panel.handleManualToggle() == .none)
        #expect(panel.handleDragEnded(succeeded: false) == .finalizeHideAfterDrag)
        #expect(panel.handleDragEnded(succeeded: false) == .none)
        #expect(panel.state == .hidden)
        #expect(panel.handleFourFingerTap(appAllowed: true) == .showImmediately)
        #expect(panel.handleDragBegan() == .hideImmediatelyForDrag)
        #expect(panel.handleDragEnded(succeeded: false) == .restoreImmediatelyAfterCancelledDrag)
    }
    @Test("BrowserStateStore persists and restores every required exploration state field")
    func statePersistenceRoundTrip() throws {
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("glint_state_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let store1 = BrowserStateStore(storageURL: tmpURL)
        store1.update { s in
            s.selectedFolderPath = "/Samples/Drums/Kicks"
            s.expandedFolderPaths = ["/Samples", "/Samples/Drums"]
            s.fileListScrollOffset = 420.5
            s.folderTreeScrollOffset = 88.0
            s.searchQuery = "modern kick"
            s.searchScope = .currentFolder
            s.selectedFilePaths = ["/Samples/Drums/Kicks/Kick 01.wav", "/Samples/Drums/Kicks/Kick 02.wav"]
            s.sidebarWidth = 250
            s.previewMode = .selection
            s.isLoopEnabled = true
            s.volume = 0.65
        }

        // Older Glint builds wrote unused panel geometry. Decode it without losing any live state.
        let data = try Data(contentsOf: tmpURL)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["panelWidth"] = 900
        legacy["panelHeight"] = 620
        try JSONSerialization.data(withJSONObject: legacy).write(to: tmpURL)
        let store2 = BrowserStateStore(storageURL: tmpURL)
        let restored = store2.state
        #expect(restored.selectedFolderPath == "/Samples/Drums/Kicks")
        #expect(restored.expandedFolderPaths == ["/Samples", "/Samples/Drums"])
        #expect(restored.fileListScrollOffset == 420.5)
        #expect(restored.folderTreeScrollOffset == 88.0)
        #expect(restored.searchQuery == "modern kick")
        #expect(restored.searchScope == .currentFolder)
        #expect(restored.selectedFilePaths.count == 2)
        #expect(restored.sidebarWidth == 250)
        #expect(restored.previewMode == .selection)
        #expect(restored.isLoopEnabled == true)
        #expect(abs(restored.volume - 0.65) < 0.001)
    }

    @Test("BrowserStateStore deferred updates coalesce disk writes and flush durably, and FileMetadataRecord preserves CoW value semantics")
    func deferredStateCoalescingAndMetadataCoW() {
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("glint_deferred_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let store = BrowserStateStore(storageURL: tmpURL)
        for i in 1...50 {
            store.updateDeferred({ s in
                s.volume = Float(i) / 50.0
                s.searchQuery = "query_\(i)"
            }, debounceSeconds: 5.0)
        }
        // In-memory state is immediately coherent even before disk flush
        #expect(store.state.searchQuery == "query_50")
        #expect(abs(store.state.volume - 1.0) < 0.001)

        // Explicit flush writes final coalesced state synchronously to disk
        store.flush()
        let reloaded = BrowserStateStore(storageURL: tmpURL)
        #expect(reloaded.state.searchQuery == "query_50")
        #expect(abs(reloaded.state.volume - 1.0) < 0.001)

        // Copy-on-Write value semantics verification on FileMetadataRecord
        let original = FileMetadataRecord(
            path: "/Samples/Loop.wav",
            fileSize: 4096,
            mtime: 100.0,
            duration: 4.0,
            bpm: 120.0,
            bpmSource: .filename
        )
        var mutated = original
        mutated.bpm = 140.0
        mutated.bpmSource = .analyzed
        #expect(original.bpm == 120.0)
        #expect(original.bpmSource == .filename)
        #expect(mutated.bpm == 140.0)
        #expect(mutated.bpmSource == .analyzed)
        #expect(original != mutated)
    }
}
