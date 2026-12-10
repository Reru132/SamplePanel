import AppKit
import GlintCore
import OSLog

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    #if GLINT_UI_TEST_HOOKS
    private let settingsStore = SettingsStore(storageURL: UITestHooks.fixtureURL("settings.json"))
    private let stateStore = BrowserStateStore(storageURL: UITestHooks.fixtureURL("browser_state.json"))
    #else
    private let settingsStore = SettingsStore()
    private let stateStore = BrowserStateStore()
    #endif
    private let audioEngine = AudioPreviewEngine()
    private var searchIndex: SQLiteSearchIndex!
    private var libraryManager: LibraryManager!
    private var multitouchMonitor: MultitouchMonitor!
    private var hotKeyController: GlobalHotKeyController!
    private var panelController: PanelController!
    private var settingsWindowController: SettingsWindowController?
    private var statusItem: NSStatusItem!
    private var lastExternalApp: AllowedApp?
    private var workspaceObserver: NSObjectProtocol?
    private var settingsObserver: NSObjectProtocol?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        do {
            #if GLINT_UI_TEST_HOOKS
            searchIndex = try SQLiteSearchIndex(databaseURL: UITestHooks.fixtureURL("search_index.sqlite"))
            #else
            searchIndex = try SQLiteSearchIndex()
            #endif
        } catch {
            // The persistent database may be temporarily inaccessible; never replace it on failure.
            Logger(subsystem: "com.glint.app", category: "Storage").error(
                "Opening the persistent index failed; usage in this launch will not be saved: \(String(describing: error), privacy: .private)")
            searchIndex = try! SQLiteSearchIndex(inMemory: true)
        }

        libraryManager = LibraryManager(settingsStore: settingsStore, searchIndex: searchIndex)
        #if GLINT_UI_TEST_HOOKS
        if !UITestHooks.usesStaticIndex { libraryManager.startMonitoring() }
        #else
        libraryManager.startMonitoring()
        #endif

        panelController = PanelController(
            libraryManager: libraryManager,
            audioEngine: audioEngine,
            stateStore: stateStore,
            settingsStore: settingsStore
        )
        panelController.onRequestOpenSettings = { [weak self] in
            self?.openSettings()
        }
        panelController.onRequestAddLibrary = { [weak self] in
            self?.promptAddLibrary()
        }
        panelController.onVisibilityChanged = { [weak self] _ in
            self?.updateMultitouchListeningState()
        }
        #if GLINT_UI_TEST_HOOKS
        UITestHooks.shared.install(panelController: panelController, audioEngine: audioEngine)
        #endif

        hotKeyController = GlobalHotKeyController()
        hotKeyController.onTrigger = { [weak self] in
            self?.panelController.toggleManually()
        }
        hotKeyController.update(settingsStore.settings.globalHotKey)

        multitouchMonitor = MultitouchMonitor(config: settingsStore.settings.tapConfig)
        multitouchMonitor.onFourFingerTap = { [weak self] in self?.handleFourFingerTap() }
        multitouchMonitor.start(initiallyActive: shouldListenForMultitouchNow())

        trackExternalFrontmostApps()
        settingsObserver = NotificationCenter.default.addObserver(
            forName: SettingsStore.didChangeNotification,
            object: settingsStore,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hotKeyController.update(self.settingsStore.settings.globalHotKey)
                self.updateMultitouchListeningState()
            }
        }
        setupStatusBarItem()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        panelController.browserVC.persistState(immediate: true)
        multitouchMonitor.stop()
        libraryManager.stopMonitoring()
        audioEngine.stopPlayback()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
    }

    private func trackExternalFrontmostApps() {
        recordCurrentExternalApp()
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self else { return }
                if let app, let allowed = AllowedApp.from(app) {
                    self.lastExternalApp = allowed
                }
                self.panelController.handleFrontmostApplicationDidActivate(app)
                self.updateMultitouchListeningState()
            }
        }
    }

    /// Keeps Multitouch HID callbacks paused (~0.005% CPU) when hidden outside allowed apps,
    /// and resumes in ~0.3ms as soon as an allowed app comes to front or Global mode is enabled.
    private func shouldListenForMultitouchNow() -> Bool {
        if panelController.isVisible {
            return true
        }
        let frontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return settingsStore.settings.shouldActivateForFrontmostApp(bundleIdentifier: frontBundleID)
    }

    private func updateMultitouchListeningState() {
        multitouchMonitor.setActiveListening(shouldListenForMultitouchNow())
    }

    private func recordCurrentExternalApp() {
        if let front = NSWorkspace.shared.frontmostApplication, let allowed = AllowedApp.from(front) {
            lastExternalApp = allowed
        }
    }

    private func handleFourFingerTap() {
        let frontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let allowed = settingsStore.settings.shouldActivateForFrontmostApp(bundleIdentifier: frontBundleID)
        panelController.handleFourFingerTap(appAllowed: allowed)
    }

    // MARK: - Menu Bar

    private func setupStatusBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(named: "StatusBarMark")
                ?? NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: nil)
            image?.isTemplate = true
            image?.accessibilityDescription = AppIdentity.displayName
            button.image = image
            button.toolTip = "\(AppIdentity.displayName) — Spotlight Music Browser"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = settingsStore.settings
        hotKeyController.update(settings.globalHotKey)

        menu.addItem(ActionMenuItem(title: panelController.isVisible ? "Hide \(AppIdentity.displayName)" : "Open \(AppIdentity.displayName)") { [weak self] in
            self?.panelController.toggleManually()
        })
        menu.addItem(.separator())

        let statusInfo = NSMenuItem(title: "Trackpad: \(multitouchMonitor.status.summary)", action: nil, keyEquivalent: "")
        statusInfo.isEnabled = false
        menu.addItem(statusInfo)

        if let hotKey = settings.globalHotKey {
            let suffix = hotKeyController.status == .active ? "" : " — registration failed"
            let hotKeyInfo = NSMenuItem(title: "Hotkey: \(hotKey.displayString)\(suffix)", action: nil, keyEquivalent: "")
            hotKeyInfo.isEnabled = false
            menu.addItem(hotKeyInfo)
        }

        let modeDesc = settings.activationMode == .global
            ? "Trigger: All Apps (Global)"
            : "Trigger: Allowed Apps (\(settings.allowedApps.count))"
        let modeInfo = NSMenuItem(title: modeDesc, action: nil, keyEquivalent: "")
        modeInfo.isEnabled = false
        menu.addItem(modeInfo)

        menu.addItem(ActionMenuItem(
            title: "Enable Globally (All Apps)",
            state: settings.activationMode == .global ? .on : .off
        ) { [weak self] in
            self?.settingsStore.update { s in
                s.activationMode = (s.activationMode == .global) ? .allowlist : .global
            }
        })

        if settings.activationMode == .allowlist, let external = lastExternalApp,
           !settings.allowedApps.contains(where: { $0.bundleIdentifier == external.bundleIdentifier }) {
            menu.addItem(ActionMenuItem(title: "Allow “\(external.displayName)”") { [weak self] in
                self?.settingsStore.addAllowedApp(external)
            })
        }

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "Add Library Folder…") { [weak self] in self?.promptAddLibrary() })
        menu.addItem(ActionMenuItem(title: "Settings…", keyEquivalent: ",") { [weak self] in self?.openSettings() })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "Quit \(AppIdentity.displayName)", keyEquivalent: "q") { NSApp.terminate(nil) })
    }

    private func openSettings() {
        if settingsWindowController == nil {
            let controller = SettingsWindowController(
                settingsStore: settingsStore,
                libraryManager: libraryManager,
                multitouchMonitor: multitouchMonitor,
                audioEngine: audioEngine,
                globalHotKeyController: hotKeyController
            )
            controller.onClose = { [weak self] in
                self?.settingsWindowController = nil
            }
            settingsWindowController = controller
        }
        settingsWindowController?.present()
    }

    private func promptAddLibrary() {
        if panelController.isVisible { panelController.dismissIfVisible() }
        NSApp.activate()
        NSOpenPanel.chooseLibraryFolders(registerInto: libraryManager)
    }
}
