import AppKit
import Carbon.HIToolbox
import GlintCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// The store is authoritative. Keep one observable snapshot, not a second set of
/// preferences to synchronize. Slider drafts are committed when editing ends.
@MainActor @Observable
private final class SettingsModel {
    let store: SettingsStore
    let libraries: LibraryManager
    let monitor: MultitouchMonitor
    let engine: AudioPreviewEngine
    let hotKeys: GlobalHotKeyController
    var settings: AppSettings
    var tapDuration: Double
    var swipePercent: Double
    var launchAtLogin: Bool
    var loginMessage: String?
    var hotKeyStatus: GlobalHotKeyStatus

    init(_ store: SettingsStore, _ libraries: LibraryManager, _ monitor: MultitouchMonitor,
         _ engine: AudioPreviewEngine, _ hotKeys: GlobalHotKeyController) {
        self.store = store
        self.libraries = libraries
        self.monitor = monitor
        self.engine = engine
        self.hotKeys = hotKeys
        hotKeys.update(store.settings.globalHotKey)
        self.hotKeyStatus = hotKeys.status
        let s = store.settings
        settings = s
        tapDuration = s.tapConfig.maxTapDuration * 1000
        swipePercent = Double(s.tapConfig.maxNormalizedMovement) * 100
        launchAtLogin = SMAppService.mainApp.status == .enabled || s.launchAtLogin
    }

    func binding<T>(_ key: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { self.settings[keyPath: key] }, set: { value in
            self.store.update { $0[keyPath: key] = value }
            self.settings = self.store.settings
        })
    }

    func setGlobalHotKey(_ shortcut: GlobalKeyboardShortcut?) {
        store.update { $0.globalHotKey = shortcut }
        settings = store.settings
        hotKeys.update(settings.globalHotKey)
        hotKeyStatus = hotKeys.status
    }

    func setHotKeyRecording(_ recording: Bool) {
        hotKeys.setSuspended(recording)
        hotKeyStatus = hotKeys.status
    }

    var hotKeyErrorMessage: String? {
        guard case .failed(let code) = hotKeyStatus else { return nil }
        if code == eventHotKeyExistsErr {
            return "This shortcut is already in use. Choose a different combination."
        }
        return "macOS could not register this shortcut (error \(code)). Choose a different combination."
    }

    func setLogin(_ enabled: Bool) {
        loginMessage = nil
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLogin = enabled
            store.update { $0.launchAtLogin = enabled }
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginMessage = "Login item requires launching \(AppIdentity.displayName).app from Applications (Error: \(error.localizedDescription))."
        }
    }

    func finishTuning(_ editing: Bool) {
        guard !editing else { return }
        store.update {
            $0.tapConfig.maxTapDuration = tapDuration / 1000
            $0.tapConfig.maxNormalizedMovement = Float(swipePercent / 100)
        }
        monitor.updateConfig(store.settings.tapConfig)
    }

    func chooseApplications() {
        let panel = NSOpenPanel()
        panel.title = "Choose Application"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { continue }
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? url.deletingPathExtension().lastPathComponent
            store.addAllowedApp(AllowedApp(bundleIdentifier: id, displayName: name, appPath: url.path))
        }
    }

    func runningApps() -> [AllowedApp] {
        let existing = Set(settings.allowedApps.map(\.bundleIdentifier))
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular,
                  let allowed = AllowedApp.from(app),
                  !existing.contains(allowed.bundleIdentifier) else { return nil }
            return allowed
        }.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func chooseLibraries() {
        NSOpenPanel.chooseLibraryFolders(title: "Register Sample / Music Library Folder", registerInto: libraries)
    }
}

private struct SettingsRootView: View {
    @Bindable var vm: SettingsModel
    private enum Pane { case general, libraries, diagnostics }
    @State private var pane = Pane.general

    var body: some View {
        TabView(selection: $pane) {
            generalTab.tabItem { Label("General", systemImage: "hand.tap") }.tag(Pane.general)
            LibrarySettings(vm: vm).tabItem { Label("Libraries", systemImage: "books.vertical") }.tag(Pane.libraries)
            Group {
                // The expensive subtree (including its subscriptions/tasks) exists only when selected.
                if pane == .diagnostics { DiagnosticSettings(vm: vm) } else { Color.clear }
            }.tabItem { Label("Diagnostics", systemImage: "waveform.path.ecg") }.tag(Pane.diagnostics)
        }
        .padding(16)
        .frame(width: 540, height: 535)
        .onReceive(NotificationCenter.default.publisher(for: SettingsStore.didChangeNotification).receive(on: DispatchQueue.main)) { _ in
            vm.settings = vm.store.settings
            vm.hotKeyStatus = vm.hotKeys.status
        }
    }

    private var generalTab: some View {
        Form {
            Section("4-Finger Tap Activation") {
                Picker("Active Scope", selection: vm.binding(\.activationMode)) {
                    ForEach(ActivationMode.allCases, id: \.self) { Text($0.displayTitle).tag($0) }
                }.pickerStyle(.segmented)
                if vm.settings.activationMode == .allowlist {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Allowed Applications").font(.subheadline.weight(.medium))
                            Spacer()
                            Menu("Add Running App") {
                                let running = vm.runningApps()
                                if running.isEmpty { Text("No other apps running") }
                                ForEach(running) { app in
                                    Button(app.displayName) { vm.store.addAllowedApp(app) }
                                }
                            }.menuStyle(.borderlessButton).fixedSize()
                            Button("Add App…") { vm.chooseApplications() }
                        }
                        if vm.settings.allowedApps.isEmpty {
                            Text("No applications added yet. Add your DAW(s) or switch to Global mode.")
                                .font(.caption).foregroundStyle(.secondary).padding(.vertical, 8)
                        } else {
                            List(vm.settings.allowedApps) { app in
                                HStack {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(app.displayName).font(.body)
                                        Text(app.bundleIdentifier).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(role: .destructive) { vm.store.removeAllowedApp(bundleIdentifier: app.bundleIdentifier) }
                                        label: { Image(systemName: "trash") }
                                        .buttonStyle(.borderless)
                                }
                            }.frame(height: 120).clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
            Section("Keyboard Shortcut Activation") {
                HStack {
                    Text("Global Hotkey")
                    Spacer()
                    KeyboardShortcutRecorder(
                        shortcut: vm.settings.globalHotKey,
                        onCapture: { captured in vm.setGlobalHotKey(captured) },
                        onRecordingChanged: { recording in vm.setHotKeyRecording(recording) }
                    )
                    if vm.settings.globalHotKey != nil {
                        Button("Clear") { vm.setGlobalHotKey(nil) }
                            .controlSize(.small)
                    }
                }
                if let error = vm.hotKeyErrorMessage {
                    Text(error).font(.caption).foregroundStyle(.orange)
                } else {
                    Text("Exclusive system-wide shortcut; no Accessibility permission. When active, it takes precedence over conflicting shortcuts. Requires ⌘, ⌥, or ⌃.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Panel Display & Startup") {
                Picker("Panel Position", selection: vm.binding(\.panelPositionMode)) {
                    ForEach(PanelPositionMode.allCases, id: \.self) { Text($0.displayTitle).tag($0) }
                }.pickerStyle(.segmented)
                Toggle("Launch \(AppIdentity.displayName) at Login", isOn: Binding(get: { vm.launchAtLogin }, set: vm.setLogin))
                if let msg = vm.loginMessage { Text(msg).font(.caption).foregroundStyle(.orange) }
                HStack {
                    Text("Max Tap Duration: \(Int(vm.tapDuration)) ms").frame(width: 190, alignment: .leading)
                    Slider(value: $vm.tapDuration, in: 180...500, step: 10, onEditingChanged: vm.finishTuning)
                }
                HStack {
                    Text("Swipe Rejection: \(String(format: "%.1f%%", vm.swipePercent))").frame(width: 190, alignment: .leading)
                    Slider(value: $vm.swipePercent, in: 3...12, step: 0.5, onEditingChanged: vm.finishTuning)
                }
            }
        }.formStyle(.grouped)
    }
}

private struct LibrarySettings: View {
    let vm: SettingsModel
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Registered Libraries are indexed for instant multi-keyword search and watched via FSEvents.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Add Folder…") { vm.chooseLibraries() }
            }
            if vm.settings.libraries.isEmpty {
                ContentUnavailableView("No Registered Libraries", systemImage: "folder.badge.plus",
                    description: Text("Add sample packs or project folders for instant search. Unregistered folders remain browsable from Locations."))
            } else {
                List(vm.settings.libraries) { lib in
                    HStack {
                        Image(systemName: lib.isAvailable ? "folder.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(lib.isAvailable ? Color.accentColor : Color.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(lib.displayName).font(.body.weight(.medium))
                            Text(lib.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            Text(status(for: lib, revision: revision)).font(.caption2).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button { vm.libraries.reindexLibrary(id: lib.id) } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).help("Re-index Library")
                        Button(role: .destructive) { vm.libraries.unregisterLibrary(id: lib.id) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Remove Library")
                    }.padding(.vertical, 2)
                }.clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: LibraryManager.libraryStatusDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: LibraryManager.librariesDidUpdateNotification))
            .receive(on: DispatchQueue.main)) { _ in revision &+= 1 }
    }

    private func status(for lib: LibraryFolder, revision: Int) -> String {
        switch vm.libraries.status(for: lib.id) {
        case .idle(let n): "\(n) files indexed"
        case .indexing(let n): "Indexing (\(n)…)"
        case .offline: "Offline / Disconnected"
        case .accessDenied: "Access Denied"
        case .error(let msg): "Error: \(msg)"
        }
    }
}

private struct DiagnosticSettings: View {
    let vm: SettingsModel
    @State private var refresh = 0
    @State private var progress = 0
    @State private var historyRevision = 0
    @State private var summary = AnalysisProgressSummary()
    @State private var phase = "Idle"
    @State private var indexed = 0
    @State private var history = 0
    @State private var listener = "—"
    @State private var pcm = "—"

    var body: some View {
        Form {
            Section("Trackpad Gesture Engine") {
                LabeledContent("MultitouchSupport", value: listener)
                Button("Reconnect Trackpad Devices") {
                    vm.monitor.restartDevices()
                    listener = vm.monitor.status.summary
                }
            }
            Section("Index, Analysis & Audio Preview Cache") {
                Toggle("Background Audio Analysis (Similarity, BPM & Key)", isOn: vm.binding(\.backgroundAnalysisEnabled))
                LabeledContent("Analysis Status", value: phase)
                LabeledContent("Indexed Files", value: "\(indexed)")
                LabeledContent("Metadata Cached", value: "\(summary.metadataIndexedCount) / \(summary.metadataEligibleCount)")
                LabeledContent("Similarity Features", value: "\(summary.embeddingsReadyCount) / \(summary.totalAudioFiles) · \(summary.embeddingsPendingCount) pending" + suffix(summary.embeddingsFailedCount, summary.embeddingsNotApplicableCount))
                LabeledContent("BPM, Key & Root", value: "\(summary.musicalAnalyzedCount) analyzed · \(summary.musicalPendingCount) pending" + suffix(summary.musicalFailedCount, summary.musicalNotApplicableCount))
                LabeledContent("Index & Feature DB", value: DisplayFormatters.string(fromFileBytes: summary.databaseSizeBytes))
                LabeledContent("Audio PCM Cache", value: pcm)
                LabeledContent("Recently Used History", value: "\(history) files")
                HStack {
                    Button("Refresh") { refresh &+= 1 }
                    Button("Re-analyze Libraries") { Task { await vm.libraries.reanalyzeAllLibraries() } }
                    Spacer()
                    Button("Clear History", role: .destructive) { Task { await vm.libraries.clearUsageHistory() } }
                        .disabled(history == 0)
                }
                .controlSize(.small)
            }
        }
        .formStyle(.grouped)
        .task(id: refresh, priority: .utility) {
            listener = vm.monitor.status.summary
            pcm = ByteCountFormatter.string(fromByteCount: Int64(vm.engine.cachedPCMBytes + vm.engine.cachedStretchedPCMBytes), countStyle: .memory)
        }
        .onReceive(NotificationCenter.default.publisher(for: BackgroundAnalysisCoordinator.progressDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: LibraryManager.librariesDidUpdateNotification),
                   NotificationCenter.default.publisher(for: LibraryManager.fileTreeDidReconcileNotification))
            .throttle(for: .milliseconds(200), scheduler: DispatchQueue.main, latest: true)) { _ in progress &+= 1 }
        .task(id: [progress, refresh]) {
            let s = await vm.libraries.analysisProgressSummary()
            let count = await vm.libraries.totalIndexedFileCount()
            guard !Task.isCancelled else { return }
            indexed = count
            summary = s
            let state = vm.libraries.analysisCoordinator.currentPhase
            phase = state == .idle && s.hasPendingWork ? "Waiting to retry" : state.displayLabel
        }
        .onReceive(NotificationCenter.default.publisher(for: LibraryManager.usageHistoryDidUpdateNotification)
            .receive(on: DispatchQueue.main)) { _ in historyRevision &+= 1 }
        .task(id: [historyRevision, refresh]) {
            let count = await vm.libraries.usageHistoryCount()
            if !Task.isCancelled { history = count }
        }
    }

    private func suffix(_ failed: Int, _ na: Int) -> String {
        (failed > 0 ? " · \(failed) failed" : "") + (na > 0 ? " · \(na) n/a" : "")
    }
}

@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    public var onClose: (() -> Void)?

    init(settingsStore: SettingsStore, libraryManager: LibraryManager, multitouchMonitor: MultitouchMonitor,
                audioEngine: AudioPreviewEngine, globalHotKeyController: GlobalHotKeyController) {
        let vm = SettingsModel(settingsStore, libraryManager, multitouchMonitor, audioEngine, globalHotKeyController)
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsRootView(vm: vm)))
        window.title = "\(AppIdentity.displayName) Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func present() {
        // Cooperative `activate()` does not activate an accessory app on macOS 26/27, so its
        // Settings window cannot receive keyboard input. The older AppKit entry point still does.
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        onClose?()
    }
}
