#if GLINT_UI_TEST_HOOKS
// In-process AppKit test driver. Requires both a GLINT_UI_TEST_HOOKS build and an explicit
// GLINT_UI_TEST_FIXTURE directory. Compiled out of the distributed app. Synthesized input
// exercises views/responders without requiring system-wide event injection.
import AppKit
import AVFAudio
import QuartzCore
import GlintCore
import Synchronization

@MainActor
final class UITestHooks {
    static let shared = UITestHooks()

    private var port: CFMessagePort?
    private weak var panelController: PanelController?
    private var audioEngine: AudioPreviewEngine?
    private var hoverPCMProbe: HoverPCMProbe?
    private var activeTrackingAreas: [ObjectIdentifier: NSTrackingArea] = [:]
    private var eventNumber = 1000
    private var dragEvents: [String] = []
    private var scrollExerciseTimer: Timer?
    private var scrollExerciseTicks = 0
    private var dragImageInfo: [String] = []

    var searchStarts = 0
    var listReplacements = 0

    static let fixtureDirectory: URL? = {
        guard let path = ProcessInfo.processInfo.environment["GLINT_UI_TEST_FIXTURE"] else { return nil }
        for file in ["settings.json", "browser_state.json", "search_index.sqlite"] {
            precondition(FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(file)), "Missing UI test fixture: \(file)")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }()

    static func fixtureURL(_ file: String) -> URL? {
        fixtureDirectory?.appendingPathComponent(file)
    }

    static var usesStaticIndex: Bool {
        fixtureDirectory != nil && ProcessInfo.processInfo.environment["GLINT_UI_TEST_STATIC_INDEX"] == "1"
    }

    func recordDrag(_ event: String, panel: NSPanel) {
        guard port != nil else { return }
        dragEvents.append("\(event) t=\(now()) alpha=\(panel.alphaValue) ignoresMouse=\(panel.ignoresMouseEvents) key=\(panel.isKeyWindow) frame=\(rectString(panel.frame))")
        if dragEvents.count > 20 { dragEvents.removeFirst() }
    }

    func recordDragImages(_ session: NSDraggingSession, in view: NSView) {
        dragImageInfo = []
        session.enumerateDraggingItems(options: [], for: view, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, index, _ in
            let url = (item.item as? NSPasteboardItem)?.string(forType: .fileURL) ?? "-"
            self.dragImageInfo.append("item=\(index) frame=\(self.rectString(item.draggingFrame)) url=\(url)")
        }
    }

    func install(panelController: PanelController, audioEngine: AudioPreviewEngine) {
        guard Self.fixtureDirectory != nil else { return }
        self.panelController = panelController
        self.audioEngine = audioEngine

        var context = CFMessagePortContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        let callback: CFMessagePortCallBack = { _, _, data, _ in
            let text = data.flatMap { String(data: $0 as Data, encoding: .utf8) } ?? ""
            let reply: String = MainActor.assumeIsolated { UITestHooks.shared.handle(text) }
            return Unmanaged.passRetained(Data(reply.utf8) as CFData)
        }
        var shouldFree: DarwinBoolean = false
        let portName = ProcessInfo.processInfo.environment["GLINT_UI_TEST_PORT"] ?? "com.glint.uitest"
        guard let local = CFMessagePortCreateLocal(nil, portName as CFString, callback, &context, &shouldFree) else {
            NSLog("[UITestHooks] failed to create message port")
            return
        }
        port = local
        let source = CFMessagePortCreateRunLoopSource(nil, local, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        NSLog("[UITestHooks] listening on %@", portName)
    }

    // MARK: - Command Dispatch

    private func handle(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).map(String.init)
        guard let cmd = parts.first else { return "err empty" }
        let arg = parts.count > 1 ? parts[1] : ""
        guard let pc = panelController else { return "err no panel" }
        let panel = pc.window

        switch cmd {
        case "ping":
            return "pong"
        case "show":
            if !pc.isVisible { pc.toggleManually() }
            return "ok"
        case "yieldFocus":
            // Compositor benchmarks need a visible panel, but needn't take the user's input.
            panel.ignoresMouseEvents = true
            panel.resignKey()
            return "ok"
        case "scrollExercise":
            guard let duration = Double(arg), (1...60).contains(duration) else { return "err duration" }
            startScrollExercise(pc, duration: duration)
            return "ok"
        case "exerciseTicks":
            return String(scrollExerciseTicks)
        case "invoke":
            pc.handleFourFingerTap(appAllowed: arg != "blocked")
            return "ok"
        case "loadPreviewRow", "playRow":
            let entries = pc.browserVC.fileListVC.currentEntries
            guard let row = Int(arg), entries.indices.contains(row) else { return "err row" }
            audioEngine?.preview(entry: entries[row], autoPlay: cmd == "playRow")
            return "ok"
        case "renderDragImage":
            let values = arg.split(separator: " ", maxSplits: 1).map(String.init)
            let entries = pc.browserVC.fileListVC.currentEntries
            guard values.count == 2, let row = Int(values[0]), entries.indices.contains(row) else { return "err row path" }
            let image = FileListViewController.dragImage(for: entries[row], appearance: panel.effectiveAppearance)
            guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else { return "err png" }
            do { try png.write(to: URL(fileURLWithPath: values[1])) } catch { return "err write \(error)" }
            return "ok \(image.size.width)x\(image.size.height)"
        case "dragImages":
            return dragImageInfo.joined(separator: "\n")
        case "selectRows":
            guard let table = fileTable(panel) else { return "err table" }
            let rows = arg.split(separator: " ").compactMap { Int($0) }.filter { $0 >= 0 && $0 < table.numberOfRows }
            guard !rows.isEmpty else { return "err rows" }
            table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
            return "ok"
        case "volume":
            guard let value = Double(arg), (0...1).contains(value),
                  let slider = findControl(in: panel.contentView, where: { $0.accessibilityLabel() == "Preview Volume" }) as? NSSlider else { return "err volume" }
            slider.doubleValue = value
            _ = slider.sendAction(slider.action, to: slider.target)
            return "ok"
        case "layoutInfo":
            var lines: [String] = []
            if let table = fileTable(panel) {
                let col = table.rect(ofColumn: 0)
                let cell = table.view(atColumn: 0, row: 1, makeIfNecessary: false)
                lines.append("table=\(table.frame) column=\(col) cell=\(cell?.frame ?? .zero) insets=\(table.enclosingScrollView?.contentInsets ?? NSEdgeInsets())")
            }
            walk(panel.contentView) { view in
                if let scroll = view as? NSScrollView {
                    lines.append("scroll=\(scroll.documentView is NSOutlineView ? "folders" : "files") style=\(scroll.scrollerStyle.rawValue) preferred=\(NSScroller.preferredScrollerStyle.rawValue) gutter=\(scroll.bounds.width - scroll.contentSize.width) autohide=\(scroll.autohidesScrollers)")
                }
                if let field = view as? NSTextField, field.accessibilityLabel() == "Search samples" {
                    lines.append("placeholder=\(field.placeholderString ?? "-")")
                }
            }
            if let table = fileTable(panel), table.rows(in: table.visibleRect).length > 0,
               let row = table.rowView(atRow: table.rows(in: table.visibleRect).location, makeIfNecessary: false) {
                walk(row) { view in
                    if let field = view as? NSTextField {
                        lines.append("field=\(field.stringValue) width=\(field.frame.width) hidden=\(field.isHidden)")
                    }
                }
            }
            return lines.joined(separator: "\n")
        case "searchUpdates":
            return "search=\(searchStarts) list=\(listReplacements)"
        case "tipRegistrations":
            var tips: [String] = []
            for window in NSApp.windows where window.isVisible {
                walk(window.contentView) { view in
                    if let tip = view.toolTip { tips.append("\(type(of: view))\t\(tip)") }
                }
            }
            return tips.joined(separator: "\n")
        case "popoverText":
            var text: [String] = []
            for window in NSApp.windows where window !== panel && window.isVisible {
                walk(window.contentView) { view in
                    if let field = view as? NSTextField, !field.isHiddenOrHasHiddenAncestor {
                        text.append(field.stringValue)
                    }
                }
            }
            return text.joined(separator: "\n")
        case "filterLayout":
            guard let window = filterWindow else { return "{}" }
            return filterLayout(window)
        case "clickFilter":
            let nums = arg.split(separator: " ").compactMap { Double($0) }
            guard let window = filterWindow, nums.count == 2 else { return "err clickFilter x y" }
            let point = window.convertPoint(toScreen: NSPoint(x: nums[0], y: nums[1]))
            DispatchQueue.main.async { self.click(atScreen: point, panel: window) }
            return "ok"
        case "fileScrollGeometry":
            guard let table = fileTable(panel), let scroll = table.enclosingScrollView else { return "err no table" }
            let clip = scroll.contentView
            var low = clip.bounds, high = clip.bounds
            low.origin.y = -1_000_000
            high.origin.y = 1_000_000
            let minY = clip.constrainBoundsRect(low).minY
            let maxY = clip.constrainBoundsRect(high).minY
            return "y=\(clip.bounds.minY) min=\(minY) max=\(maxY) clipH=\(clip.bounds.height) " +
                   "documentH=\(table.frame.height) visibleRows=\(table.rows(in: table.visibleRect).length)"
        case "fileTip":
            guard let tip = panel.childWindows?.first(where: { String(describing: type(of: $0)) == "FileRowToolTipPanel" }),
                  tip.isVisible else { return "hidden" }
            var text = ""
            walk(tip.contentView) { if let field = $0 as? NSTextField { text = field.stringValue } }
            let info = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            let composited = info?.contains { $0[kCGWindowNumber as String] as? Int == tip.windowNumber } == true
            return "onscreen=\(composited) ignoresMouse=\(tip.ignoresMouseEvents) key=\(tip.isKeyWindow) frame=\(rectString(tip.frame)) text=\(text)"
        case "dragEvents":
            return dragEvents.joined(separator: "\n")
        case "simulateDragResult":
            // Test the presentation callback contract without posting a global mouse-up or performing a drop.
            guard pc.isVisible, arg == "cancel" || arg == "copy" else { return "err show the panel; use cancel or copy" }
            let list = pc.browserVC.fileListVC
            list.onDragBegan?()
            list.onDragEnded?(arg == "copy", [])
            return "ok simulated \(arg); no native drop"
        case "spaceNotification":
            // Exercises the very same observer as a system Space change, but does not switch Spaces.
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
            return "ok simulated Space notification"
        case "spaceDuringDrag":
            guard pc.isVisible else { return "err show the panel" }
            let list = pc.browserVC.fileListVC
            list.onDragBegan?()
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
            list.onDragEnded?(false, [])
            return "ok simulated Space notification and drag cancel"
        case "windowLifecycle":
            let windowNumber = panel.windowNumber
            let info = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            let composited = info?.contains { $0[kCGWindowNumber as String] as? Int == windowNumber } == true
            return "logical=\(pc.isVisible) orderedIn=\(panel.isVisible) onActiveSpace=\(panel.isOnActiveSpace) key=\(panel.isKeyWindow) onscreen=\(composited) alpha=\(panel.alphaValue)"
        case "scopeContent":
            guard let button = findControl(in: panel.contentView, where: { $0.accessibilityLabel() == "Search Scope" }) as? NSButton,
                  let cell = button.cell as? NSButtonCell else { return "err no scope button" }
            let image = cell.imageRect(forBounds: button.bounds)
            let title = cell.titleRect(forBounds: button.bounds)
            return "title=\(button.title) width=\(button.bounds.width) intrinsicWidth=\(button.intrinsicContentSize.width) image=\(image) titleRect=\(title)"
        case "rowFields", "rowAccessibility":
            guard let table = fileTable(panel), let index = Int(arg), (0..<table.numberOfRows).contains(index),
                  let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) else { return "err row not visible" }
            var result: [String] = []
            if cmd == "rowAccessibility" {
                return "label=\(cell.accessibilityLabel() ?? "-") value=\(cell.accessibilityValue() ?? "-" as Any)"
            }
            walk(cell) { view in
                if let field = view as? NSTextField {
                    result.append("field=\(field.stringValue) width=\(field.frame.width) hidden=\(field.isHidden) lineBreak=\(field.lineBreakMode.rawValue) accent=\(field.textColor == .controlAccentColor) rect=\(rectString(field.convert(field.bounds, to: nil)))")
                }
            }
            return result.joined(separator: "\n")
        case "environment":
            let ws = NSWorkspace.shared
            let screen = panel.screen ?? NSScreen.main
            let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
            return "screen=\(rectString(screen?.frame ?? .zero)) scale=\(panel.backingScaleFactor) appearance=\(panel.effectiveAppearance.name.rawValue) contrast=\(ws.accessibilityDisplayShouldIncreaseContrast) transparencyReduced=\(ws.accessibilityDisplayShouldReduceTransparency) motionReduced=\(ws.accessibilityDisplayShouldReduceMotion) locked=\(locked)"
        case "hide":
            pc.dismissIfVisible()
            return "ok"
        case "info":
            return info(pc)
        case "appearance":
            let name: NSAppearance.Name? = switch arg {
            case "light": .aqua
            case "dark": .darkAqua
            case "contrast-light": .accessibilityHighContrastAqua
            case "contrast-dark": .accessibilityHighContrastDarkAqua
            case "system": nil
            default: nil
            }
            guard name != nil || arg == "system" else { return "err appearance" }
            let appearance = name.flatMap(NSAppearance.init(named:))
            NSApp.appearance = appearance
            panel.appearance = appearance
            return "ok"
        case "size":
            let nums = arg.split(separator: " ").compactMap { Double($0) }
            guard nums.count == 2 else { return "err size w h" }
            var f = panel.frame
            let top = f.maxY
            f.size = NSSize(width: nums[0], height: nums[1])
            f.origin.y = top - f.size.height
            panel.setFrame(f, display: true)
            return "ok"
        case "centerWorkArea":
            // Matched Before/After compositor measurements only; normal invocation uses full frame.
            if let screen = panel.screen ?? NSScreen.main {
                let visible = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: (visible.midX - panel.frame.width / 2).rounded(),
                                             y: (visible.midY - panel.frame.height / 2).rounded()))
            }
            return "ok"
        case "center":
            if let screen = panel.screen ?? NSScreen.main {
                let f = PanelGeometry.frame(mode: .screenCenter, cursor: .zero, panelSize: panel.frame.size,
                                           visibleFrame: screen.visibleFrame, screenFrame: screen.frame,
                                           backingScale: screen.backingScaleFactor)
                panel.setFrame(f, display: true)
            }
            return "ok"
        case "divider":
            var split: NSSplitView?
            walk(panel.contentView) { if split == nil { split = $0 as? NSSplitView } }
            guard let split, let width = Double(arg), width.isFinite, split.arrangedSubviews.count == 2 else {
                return "err divider width"
            }
            split.setPosition(width, ofDividerAt: 0)
            return "ok \(split.arrangedSubviews[0].frame.width)"
        case "rowOrder":
            return pc.browserVC.fileListVC.currentEntries.map(\.name).joined(separator: "\n")
        case "key":
            return sendKey(named: arg, to: filterWindow ?? panel)
        case "repeatSpace":
            return sendKey(named: "space", to: panel, repeating: true)
        case "markSearchText":
            guard let editor = panel.firstResponder as? NSTextView else { return "err no editor" }
            editor.setMarkedText(arg, selectedRange: NSRange(location: arg.utf16.count, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            return editor.hasMarkedText() ? "ok" : "err no marked text"
        case "focusSidebar":
            var sidebar: NSOutlineView?
            walk(panel.contentView) { if let view = $0 as? NSOutlineView { sidebar = view } }
            guard let sidebar, panel.makeFirstResponder(sidebar) else { return "err sidebar focus" }
            return "ok"
        case "focusFiles":
            pc.browserVC.fileListVC.focusTable()
            return "ok"
        case "insert":
            // IME-safe text insertion into the current field editor (search / BPM field)
            if let editor = (filterWindow ?? panel).firstResponder as? NSTextView {
                editor.insertText(arg.replacingOccurrences(of: "\\s", with: " "), replacementRange: NSRange(location: NSNotFound, length: 0))
                return "ok"
            }
            return "err no field editor"
        case "clearfield":
            if let editor = (filterWindow ?? panel).firstResponder as? NSTextView {
                editor.selectAll(nil)
                editor.deleteBackward(nil)
                return "ok"
            }
            return "err no field editor"
        case "sidebarState":
            let state = pc.browserVC.sidebarVC.uiTestState()
            let data = try! JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        case "sidebarRestore":
            guard let data = arg.data(using: .utf8), let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "err sidebar state" }
            pc.browserVC.sidebarVC.uiTestRestore(expandedPaths: state["expandedPaths"] as? [String] ?? [],
                                                selectedPath: state["selectedPath"] as? String,
                                                scrollOrigin: (state["scrollOrigin"] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0)
            return "ok"
        case "sidebarScroll":
            guard let origin = Double(arg), origin.isFinite else { return "err origin" }
            pc.browserVC.sidebarVC.uiTestScroll(to: origin)
            return "ok"
        case "pressWindow":
            let numbers = arg.split(separator: " ").compactMap { Double($0) }
            guard numbers.count == 2, let content = panel.contentView else { return "err pressWindow x y" }
            let point = NSPoint(x: numbers[0], y: panel.frame.height - numbers[1])
            let hit = content.hitTest(content.convert(point, from: nil))
            guard let button = hit as? NSButton else { return "err not a native button: \(String(describing: hit))" }
            button.performClick(nil)
            return "ok \(type(of: button))"
        case "contextMenuState":
            guard let menu = fileTable(panel)?.menu else { return "err no file menu" }
            let items: [[String: String]] = menu.items.filter { !$0.isSeparatorItem }.map { item in
                let path: String
                if let entry = item.representedObject as? FileEntry { path = entry.path }
                else if let pair = item.representedObject as? (FileEntry, Int) { path = pair.0.path }
                else { path = item.representedObject as? String ?? "" }
                return ["title": item.title, "path": path]
            }
            let data = try! JSONSerialization.data(withJSONObject: items, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        case "cancelMenu":
            walk(panel.contentView) { ($0 as? NSTableView)?.menu?.cancelTracking() }
            return "ok"
        case "selectFolder":
            guard pc.browserVC.sidebarVC.selectFolder(atPath: arg, expandAncestors: true, notify: true, applyAccordion: true) else {
                return "err folder not found"
            }
            return "ok"
        case "fileRowRect":
            guard let idx = Int(arg), let r = fileRowScreenRect(idx, panel: panel) else { return "err row" }
            return rectString(r)
        case "bumpMetadataRow":
            let list = pc.browserVC.fileListVC
            guard let row = Int(arg), list.currentEntries.indices.contains(row),
                  var metadata = list.currentEntries[row].metadata else { return "err no row metadata" }
            metadata.bpm = (metadata.bpm ?? 100) + 1
            list.updateMetadataInPlace([metadata.path: metadata])
            return "ok"
        case "hoverPCMStart":
            guard pc.isVisible, hoverPCMProbe == nil, let audioEngine else { return "err PCM state" }
            let probe = HoverPCMProbe()
            guard let format = audioEngine.installDevicePCMTap({ pcm, time in probe.record(pcm, time: time) }) else {
                return "err no stereo device tap"
            }
            hoverPCMProbe = probe
            return "ok rate=\(format.sampleRate)"
        case "hoverPCMRead":
            return hoverPCMProbe?.result() ?? "err no PCM tap"
        case "hoverPCMStop":
            guard hoverPCMProbe != nil else { return "err no PCM tap" }
            audioEngine?.removeDevicePCMTap()
            hoverPCMProbe = nil
            return "ok"
        case "hoverRow", "hoverPCMSample":
            guard let idx = Int(arg), let r = fileRowScreenRect(idx, panel: panel) else { return "err row" }
            if cmd == "hoverPCMSample" {
                guard let hoverPCMProbe else { return "err no PCM tap" }
                hoverPCMProbe.arm()
            }
            hover(atScreen: NSPoint(x: r.minX + min(160, r.width * 0.35), y: r.midY), panel: panel)
            return "ok"
        case "hoverScreen", "routedMoveScreen":
            let nums = arg.split(separator: " ").compactMap { Double($0) }
            guard nums.count == 2 else { return "err hoverScreen x y" }
            hover(atScreen: NSPoint(x: nums[0], y: nums[1]), panel: panel, routed: cmd == "routedMoveScreen")
            return "ok"
        case "hoverWindow":
            // window coordinates measured from the panel's TOP-left corner
            let nums = arg.split(separator: " ").compactMap { Double($0) }
            guard nums.count == 2 else { return "err hoverWindow x y" }
            let p = NSPoint(x: panel.frame.minX + nums[0], y: panel.frame.maxY - nums[1])
            hover(atScreen: p, panel: panel)
            return "ok"
        case "clickRow":
            guard let idx = Int(arg), let r = fileRowScreenRect(idx, panel: panel) else { return "err row" }
            let p = NSPoint(x: r.minX + min(160, r.width * 0.35), y: r.midY)
            DispatchQueue.main.async { self.click(atScreen: p, panel: panel) }
            return "ok"
        case "clickWindow":
            let nums = arg.split(separator: " ").compactMap { Double($0) }
            guard nums.count == 2 else { return "err clickWindow x y" }
            let p = NSPoint(x: panel.frame.minX + nums[0], y: panel.frame.maxY - nums[1])
            DispatchQueue.main.async { self.click(atScreen: p, panel: panel) }
            return "ok"
        case "rightClickWindow":
            let nums = arg.split(separator: " ").compactMap { Double($0) }
            guard nums.count == 2 else { return "err" }
            let p = NSPoint(x: panel.frame.minX + nums[0], y: panel.frame.maxY - nums[1])
            DispatchQueue.main.async { self.rightClick(atScreen: p, panel: panel) }
            return "ok"
        case "scrollWindow", "routedScrollWindow":
            // x y dy [modifiers: shift=1 option=2] [precise: 1 or 0] [CG phase] [CG momentum]
            let nums = arg.split(separator: " ").compactMap { Double($0) }
            guard nums.count >= 3 else { return "err scrollWindow x y dy" }
            let p = NSPoint(x: nums[0], y: panel.frame.height - nums[1])
            return scroll(atWindowPoint: p, deltaY: nums[2], modifiers: nums.count > 3 ? Int(nums[3]) : 0,
                          precise: nums.count <= 4 || nums[4] != 0, phase: nums.count > 5 ? Int64(nums[5]) : 0,
                          momentum: nums.count > 6 ? Int64(nums[6]) : 0, panel: panel, routed: cmd == "routedScrollWindow")
        case "pressControl":
            let root = (filterWindow ?? panel).contentView
            guard let b = findControl(in: root, where: { self.controlLabel($0) == arg }) else {
                return "err no control named \(arg)"
            }
            DispatchQueue.main.async { b.performClick(nil) }
            return "ok \(type(of: b))"
        case "chooseFilterTonic":
            guard let popup = findControl(in: filterWindow?.contentView, where: { $0 is NSPopUpButton }) as? NSPopUpButton,
                  popup.itemTitles.contains(arg) else { return "err no tonic \(arg)" }
            popup.selectItem(withTitle: arg)
            _ = popup.sendAction(popup.action, to: popup.target)
            return "ok"
        case "chooseSegment":
            // Dispatch the real segmented-control action in a currently open panel/popover.
            for window in NSApp.windows where window.isVisible {
                if let control = findControl(in: window.contentView, where: { c in
                    guard let segments = c as? NSSegmentedControl else { return false }
                    return (0..<segments.segmentCount).contains { segments.label(forSegment: $0) == arg }
                }) as? NSSegmentedControl,
                   let index = (0..<control.segmentCount).first(where: { control.label(forSegment: $0) == arg }) {
                    control.selectedSegment = index
                    _ = control.sendAction(control.action, to: control.target)
                    return "ok"
                }
            }
            return "err no visible segment \(arg)"
        case "scrollOffset":
            guard let offset = Double(arg), offset.isFinite, offset >= 0 else { return "err scroll offset" }
            pc.browserVC.fileListVC.scrollOffset = offset
            return "ok"
        case "highlightButton":
            let values = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard values.count == 2, let button = findControl(in: panel.contentView, where: { $0.accessibilityLabel() == values[1] }) as? NSButton else { return "err button" }
            // Freeze the native tracking highlight for a compositor screenshot, without dispatching an action.
            button.highlight(values[0] == "on")
            panel.displayIfNeeded()
            return "ok"
        case "previewLayout":
            return previewLayout(panel)
        case "bpmEditor":
            guard let field = findControl(in: panel.contentView, where: { $0.accessibilityLabel() == "Preview BPM" }) as? NSTextField else { return "err bpm" }
            let editor = field.currentEditor()
            return "value=\(field.stringValue) editor=\(editor?.string ?? "-") focused=\(editor != nil && panel.firstResponder === editor) selection=\(editor?.selectedRange ?? NSRange()) ring=\(field.focusRingType != .none) centered=\(field.alignment == .center)"
        case "bpmMenu":
            guard let field = findControl(in: panel.contentView, where: { $0.accessibilityLabel() == "Preview BPM" }), let menu = field.menu else { return "err bpm menu" }
            menu.delegate?.menuNeedsUpdate?(menu)
            if arg.isEmpty { return menu.items.map(\.title).joined(separator: "\n") }
            guard let item = menu.items.first(where: { $0.title.hasPrefix(arg) }) else { return "err menu item" }
            menu.performActionForItem(at: menu.index(of: item))
            return "ok"
        case "progress":
            guard let p = audioEngine?.playbackProgress else { return "err preview" }
            return "playing=\(p.isPlaying) time=\(p.currentTime) duration=\(p.duration)"
        case "controlRects":
            return controlRects(panel)
        case "layers":
            return layerStats(panel)
        case "dragRow":
            // Starts AppKit's native drag via local mouse events. The OS may need a real release to finish it.
            guard let idx = Int(arg), let r = fileRowScreenRect(idx, panel: panel) else { return "err row" }
            let p = NSPoint(x: r.minX + min(160, r.width * 0.35), y: r.midY)
            DispatchQueue.main.async { self.drag(fromScreen: p, panel: panel) }
            return "ok"
        case "modeButton", "previewMode", "focusPreviewMode":
            guard let button = findControl(in: panel.contentView, where: { $0.accessibilityLabel() == "Preview Mode" }) as? NSButton,
                  !(button is NSPopUpButton) else { return "err mode button" }
            if cmd == "modeButton" {
                return "title=\(button.title) width=\(button.bounds.width) menu=\(button.menu != nil) icon=\(button.image != nil) " +
                       "role=\(button.accessibilityRole()?.rawValue ?? "-") value=\(button.accessibilityValue() ?? "-")"
            }
            if cmd == "focusPreviewMode" {
                return panel.makeFirstResponder(button) && panel.firstResponder === button ? "ok" : "err focus"
            }
            guard let mode = PreviewMode(rawValue: arg) else { return "err mode" }
            if pc.browserVC.hoverController.previewMode != mode {
                _ = button.sendAction(button.action, to: button.target)
            }
            return "ok"
        case "playState":
            guard let engine = audioEngine else { return "err" }
            let s = engine.snapshot
            return "playing=\(s.isPlaying) path=\(s.activeFilePath ?? "-")"
        case "tempoState":
            guard let engine = audioEngine else { return "err" }
            return String(describing: engine.snapshot.tempoState)
        case "stopAudio":
            audioEngine?.stopPlayback()
            return "ok"
        case "quit":
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return "ok"
        case "render":
            // Offscreen CALayer render of the panel (materials/backdrops are NOT rendered: layout/typography check only).
            return renderPanel(panel, to: arg)
        default:
            return "err unknown \(cmd)"
        }
    }

    private func startScrollExercise(_ pc: PanelController, duration: TimeInterval) {
        let start = now()
        scrollExerciseTimer?.invalidate()
        scrollExerciseTicks = 0
        scrollExerciseTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self, weak pc] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let elapsed = self.now() - start
                guard let pc, pc.isVisible, elapsed < duration else {
                    self.scrollExerciseTimer?.invalidate()
                    self.scrollExerciseTimer = nil
                    return
                }
                let phase = elapsed.truncatingRemainder(dividingBy: 2)
                pc.browserVC.fileListVC.scrollOffset = (1 - abs(phase - 1)) * 300
                self.scrollExerciseTicks += 1
            }
        }
    }

    // MARK: - Info

    private func info(_ pc: PanelController) -> String {
        let panel = pc.window
        let f = panel.frame
        let list = pc.browserVC.fileListVC
        let entries = list.currentEntries
        let sel = list.selectedEntries.map(\.name)
        let fr = panel.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let snap = audioEngine?.snapshot
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
        var lines: [String] = []
        lines.append("visible=\(pc.isVisible) key=\(panel.isKeyWindow) alpha=\(panel.alphaValue) ignoresMouse=\(panel.ignoresMouseEvents)")
        lines.append("frame=\(rectString(f)) appActive=\(NSApp.isActive) frontmost=\(front)")
        lines.append("firstResponder=\(fr)")
        lines.append("rows=\(entries.count) selected=\(sel.prefix(4).joined(separator: "|")) scroll=\(Int(list.scrollOffset))")
        lines.append("first=\(entries.prefix(3).map(\.name).joined(separator: "|"))")
        lines.append("playing=\(snap?.isPlaying ?? false) active=\((snap?.activeFilePath as NSString?)?.lastPathComponent ?? "-")")
        if let audioEngine {
            let t = audioEngine.tempoConfig
            lines.append("bpm=\(t.targetBPM) sync=\(t.isEnabled) loop=\(audioEngine.loopEnabled) volume=\(audioEngine.volume) mode=\(pc.browserVC.hoverController.previewMode.rawValue) time=\(snap?.currentTime ?? 0)")
        }
        let split = panel.contentView.flatMap { root -> NSSplitView? in
            var result: NSSplitView?
            walk(root) { if result == nil { result = $0 as? NSSplitView } }
            return result
        }
        if let w = split?.arrangedSubviews.first?.frame.width { lines.append("sidebarWidth=\(w)") }
        walk(panel.contentView) { v in
            if let outline = v as? NSOutlineView {
                lines.append("sidebarSizeStyle=\(outline.effectiveRowSizeStyle.rawValue) rowHeight=\(outline.rowHeight)")
            }
        }
        lines.append("pointer=\(NSEvent.mouseLocation) hovered=\(pc.browserVC.hoverController.hoveredFileID ?? "-") hit=\(list.fileUnderCurrentCursor()?.path ?? "-") resizable=\(panel.styleMask.contains(.resizable))")
        lines.append("search=\(searchFieldText(panel) ?? "-")")
        return lines.joined(separator: "\n")
    }

    private func searchFieldText(_ panel: NSPanel) -> String? {
        var result: String?
        walk(panel.contentView) { v in
            if result == nil, let tf = v as? NSTextField, tf.isEditable,
               tf.accessibilityLabel() == "Search samples" || (tf.placeholderString ?? "").localizedCaseInsensitiveContains("search") {
                result = tf.stringValue
            }
        }
        return result
    }

    // MARK: - Geometry

    private func fileTable(_ panel: NSPanel) -> NSTableView? {
        var found: NSTableView?
        walk(panel.contentView) { v in
            if found == nil, let t = v as? NSTableView, !(t is NSOutlineView) { found = t }
        }
        return found
    }

    private func fileRowScreenRect(_ row: Int, panel: NSPanel) -> NSRect? {
        guard let table = fileTable(panel), row >= 0, row < table.numberOfRows else { return nil }
        table.scrollRowToVisible(row)
        let r = table.rect(ofRow: row)
        let inWindow = table.convert(r, to: nil)
        return panel.convertToScreen(inWindow)
    }

    private func rectString(_ r: NSRect) -> String {
        "\(Int(r.minX.rounded())),\(Int(r.minY.rounded())),\(Int(r.width.rounded())),\(Int(r.height.rounded()))"
    }

    // MARK: - Synthesized Input

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func warpCursor(toScreen p: NSPoint) {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: p.x, y: mainHeight - p.y))
    }

    private func hover(atScreen p: NSPoint, panel: NSPanel, routed: Bool = false) {
        warpCursor(toScreen: p)
        let winPt = panel.convertPoint(fromScreen: p)
        eventNumber += 1
        guard let moved = NSEvent.mouseEvent(
            with: .mouseMoved, location: winPt, modifierFlags: [], timestamp: now(),
            windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, clickCount: 0, pressure: 0
        ) else { return }

        if routed {
            NSApp.postEvent(moved, atStart: false)
            return
        }

        // Emulate AppKit tracking-area dispatch: exited / entered / moved for areas containing the point.
        var containing: [ObjectIdentifier: (NSTrackingArea, NSView)] = [:]
        var installedAreas = Set<ObjectIdentifier>()
        walk(panel.contentView) { v in
            guard !v.isHiddenOrHasHiddenAncestor else { return }
            let local = v.convert(winPt, from: nil)
            for area in v.trackingAreas {
                installedAreas.insert(ObjectIdentifier(area))
                let rect = area.options.contains(.inVisibleRect) ? v.visibleRect : area.rect
                if rect.contains(local) { containing[ObjectIdentifier(area)] = (area, v) }
            }
        }
        // AppKit retires tracking areas during resize/reopen. Do not synthesize a stale exit to
        // an area no longer installed: it would incorrectly erase the production show-time seed.
        for (id, area) in activeTrackingAreas where containing[id] == nil {
            if installedAreas.contains(id), area.options.contains(.mouseEnteredAndExited), let owner = area.owner as? NSResponder,
               let exited = NSEvent.enterExitEvent(with: .mouseExited, location: winPt, modifierFlags: [], timestamp: now(), windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, trackingNumber: 0, userData: nil) {
                owner.mouseExited(with: exited)
            }
        }
        for (id, pair) in containing where activeTrackingAreas[id] == nil {
            if pair.0.options.contains(.mouseEnteredAndExited), let owner = pair.0.owner as? NSResponder,
               let entered = NSEvent.enterExitEvent(with: .mouseEntered, location: winPt, modifierFlags: [], timestamp: now(), windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, trackingNumber: 0, userData: nil) {
                owner.mouseEntered(with: entered)
            }
        }
        for (_, pair) in containing where pair.0.options.contains(.mouseMoved) {
            (pair.0.owner as? NSResponder)?.mouseMoved(with: moved)
        }
        activeTrackingAreas = containing.mapValues { $0.0 }
    }

    private func click(atScreen p: NSPoint, panel: NSWindow) {
        if let panel = panel as? NSPanel {
            hover(atScreen: p, panel: panel)
        } else {
            warpCursor(toScreen: p)
        }
        let winPt = panel.convertPoint(fromScreen: p)
        eventNumber += 1
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: winPt, modifierFlags: [], timestamp: now(), windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: winPt, modifierFlags: [], timestamp: now() + 0.01, windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 0) else { return }
        NSApp.postEvent(up, atStart: false)
        panel.sendEvent(down)
    }

    private func rightClick(atScreen p: NSPoint, panel: NSPanel) {
        let winPt = panel.convertPoint(fromScreen: p)
        eventNumber += 1
        guard let down = NSEvent.mouseEvent(with: .rightMouseDown, location: winPt, modifierFlags: [], timestamp: now(), windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1) else { return }
        panel.sendEvent(down)
    }

    private func drag(fromScreen p: NSPoint, panel: NSPanel) {
        hover(atScreen: p, panel: panel)
        let winPt = panel.convertPoint(fromScreen: p)
        eventNumber += 1
        let t = now()
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: winPt, modifierFlags: [], timestamp: t, windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1) else { return }
        for i in 1...6 {
            let q = NSPoint(x: winPt.x + CGFloat(i) * 6, y: winPt.y - CGFloat(i) * 2)
            if let d = NSEvent.mouseEvent(with: .leftMouseDragged, location: q, modifierFlags: [], timestamp: t + Double(i) * 0.01, windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1) {
                NSApp.postEvent(d, atStart: false)
            }
        }
        if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: winPt.x + 40, y: winPt.y - 12), modifierFlags: [], timestamp: t + 0.1, windowNumber: panel.windowNumber, context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 0) {
            NSApp.postEvent(up, atStart: false)
        }
        panel.sendEvent(down)
    }

    private func scroll(atWindowPoint p: NSPoint, deltaY: Double, modifiers: Int, precise: Bool,
                        phase: Int64, momentum: Int64, panel: NSPanel, routed: Bool) -> String {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line,
                               wheelCount: 1, wheel1: Int32(deltaY), wheel2: 0, wheel3: 0) else { return "err cg" }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        if modifiers & 1 != 0 { cg.flags.insert(.maskShift) }
        if modifiers & 2 != 0 { cg.flags.insert(.maskAlternate) }
        if routed {
            // NSEvent(cgEvent:) flips Y against the main display. Encode a window-local
            // point for NSWindow's hit testing; do not inject a system/HID event.
            cg.location = CGPoint(x: p.x, y: CGDisplayBounds(CGMainDisplayID()).height - p.y)
        }
        guard let ev = NSEvent(cgEvent: cg), let content = panel.contentView,
              let hit = content.hitTest(content.convert(p, from: nil)) else { return "err hit" }
        if routed { panel.sendEvent(ev) } else { hit.scrollWheel(with: ev) }
        return "ok \(routed ? "NSWindow → " : "")\(type(of: hit)) dy=\(ev.scrollingDeltaY) precise=\(ev.hasPreciseScrollingDeltas) " +
               "inverse=\(ev.isDirectionInvertedFromDevice) phase=\(ev.phase.rawValue) momentum=\(ev.momentumPhase.rawValue)"
    }

    private func sendKey(named name: String, to panel: NSWindow, repeating: Bool = false) -> String {
        let table: [String: (String, UInt16, NSEvent.ModifierFlags)] = [
            "down": (String(UnicodeScalar(NSDownArrowFunctionKey)!), 125, [.numericPad, .function]),
            "up": (String(UnicodeScalar(NSUpArrowFunctionKey)!), 126, [.numericPad, .function]),
            "left": (String(UnicodeScalar(NSLeftArrowFunctionKey)!), 123, [.numericPad, .function]),
            "shiftLeft": (String(UnicodeScalar(NSLeftArrowFunctionKey)!), 123, [.numericPad, .function, .shift]),
            "right": (String(UnicodeScalar(NSRightArrowFunctionKey)!), 124, [.numericPad, .function]),
            "space": (" ", 49, []),
            "esc": ("\u{1b}", 53, []),
            "return": ("\r", 36, []),
            "tab": ("\t", 48, []),
            "cmdF": ("f", 3, [.command]),
            "cmdK": ("k", 40, [.command]),
            "cmdL": ("l", 37, [.command]),
        ]
        let spec: (String, UInt16, NSEvent.ModifierFlags)
        if let s = table[name] {
            spec = s
        } else if name.count == 1 {
            spec = (name, 0, [])
        } else {
            return "err key \(name)"
        }
        eventNumber += 1
        guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: spec.2, timestamp: now(), windowNumber: panel.windowNumber, context: nil, characters: spec.0, charactersIgnoringModifiers: spec.0, isARepeat: repeating, keyCode: spec.1),
              let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: spec.2, timestamp: now(), windowNumber: panel.windowNumber, context: nil, characters: spec.0, charactersIgnoringModifiers: spec.0, isARepeat: false, keyCode: spec.1) else {
            return "err event"
        }
        panel.sendEvent(down)
        panel.sendEvent(up)
        return "ok"
    }

    // MARK: - Hierarchy Utilities

    private func walk(_ view: NSView?, _ body: (NSView) -> Void) {
        guard let view else { return }
        body(view)
        for sub in view.subviews { walk(sub, body) }
    }

    private func findControl(in root: NSView?, where pred: (NSControl) -> Bool) -> NSControl? {
        var found: NSControl?
        walk(root) { v in
            if found == nil, let c = v as? NSControl, !c.isHiddenOrHasHiddenAncestor, pred(c) { found = c }
        }
        return found
    }

    private var filterWindow: NSWindow? {
        NSApp.windows.first { window in
            window.isVisible && findControl(in: window.contentView, where: {
                ($0 as? NSTextField)?.placeholderString == "Min BPM"
            }) != nil
        }
    }

    private func filterLayout(_ window: NSWindow) -> String {
        guard let root = window.contentView else { return "{}" }
        root.layoutSubtreeIfNeeded()
        var controls: [[String: Any]] = []
        walk(root) { view in
            guard let control = view as? NSControl, !control.isHiddenOrHasHiddenAncestor else { return }
            var details: [String: Any] = [
                "rect": rectString(control.convert(control.bounds, to: nil)),
                "enabled": control.isEnabled,
                "label": controlLabel(control)
            ]
            switch control {
            case let field as NSTextField:
                let editor = field.currentEditor() as? NSTextView
                details["text"] = field.stringValue
                details["editable"] = field.isEditable
                details["placeholder"] = field.placeholderString ?? ""
                details["focused"] = editor != nil && window.firstResponder === editor
                details["ring"] = field.focusRingType != .none
                if let editor {
                    details["selection"] = [editor.selectedRange().location, editor.selectedRange().length]
                }
            case let segments as NSSegmentedControl:
                details["segments"] = (0..<segments.segmentCount).map { segments.label(forSegment: $0) ?? "" }
                details["selected"] = segments.selectedSegment
            case let popup as NSPopUpButton:
                details["popup"] = popup.itemTitles
                details["selected"] = popup.indexOfSelectedItem
            default:
                break
            }
            controls.append(details)
        }
        let data = try! JSONSerialization.data(withJSONObject: ["window": rectString(window.frame),
                                                               "content": rectString(root.bounds), "controls": controls],
                                               options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func controlLabel(_ control: NSControl) -> String {
        if let label = control.accessibilityLabel(), !label.isEmpty { return label }
        guard let button = control as? NSButton else { return "" }
        return button.title.isEmpty ? button.image?.accessibilityDescription ?? "" : button.title
    }

    private func previewLayout(_ panel: NSPanel) -> String {
        panel.contentView?.layoutSubtreeIfNeeded()
        var preview: PreviewBarView?
        walk(panel.contentView) { if let bar = $0 as? PreviewBarView { preview = bar } }
        var lines: [String] = []
        walk(preview) { view in
            guard !view.isHiddenOrHasHiddenAncestor else { return }
            let r = view.convert(view.bounds, to: nil)
            let rect = rectString(NSRect(x: r.minX, y: panel.frame.height - r.maxY, width: r.width, height: r.height))
            if let field = view as? NSTextField {
                lines.append("field\t\(rect)\t\(field.intrinsicContentSize.width)\t\(field.accessibilityLabel() ?? "-")\t\(field.stringValue)")
            } else if let roll = view as? PianoRollView {
                lines.append("roll\t\(rect)\t\(roll.progress)")
            } else if view is WaveformView {
                lines.append("wave\t\(rect)")
            }
        }
        return lines.joined(separator: "\n")
    }
    /// Lists visible interactive controls with accessibility labels and their window rects (top-left origin).
    private func controlRects(_ panel: NSPanel) -> String {
        var out: [String] = []
        let h = panel.frame.height
        walk(panel.contentView) { v in
            guard !v.isHiddenOrHasHiddenAncestor, let c = v as? NSControl else { return }
            if c is NSTableView { return }
            let label = controlLabel(c)
            let isEditableField = (c as? NSTextField)?.isEditable == true
            guard !label.isEmpty || isEditableField else { return }
            let r = c.convert(c.bounds, to: nil)
            let tl = NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
            out.append("\(type(of: c))\t\(rectString(tl))\t\(label.prefix(60))")
        }
        return out.joined(separator: "\n")
    }

    /// Counts material views and layer-tree complexity; these are not GPU timings or render-pass counts.
    private func layerStats(_ panel: NSPanel) -> String {
        var views = 0, glass = 0, glassContainers = 0, vev = 0
        walk(panel.contentView?.superview ?? panel.contentView) { v in
            views += 1
            if v is NSGlassEffectView { glass += 1 }
            if v is NSGlassEffectContainerView { glassContainers += 1 }
            if v is NSVisualEffectView { vev += 1 }
        }
        var layers = 0, backdrops = 0
        var classes: [String: Int] = [:]
        func walkLayer(_ l: CALayer) {
            layers += 1
            let name = String(describing: type(of: l))
            if name.localizedCaseInsensitiveContains("backdrop") { backdrops += 1 }
            classes[name, default: 0] += 1
            for s in l.sublayers ?? [] { walkLayer(s) }
        }
        if let root = (panel.contentView?.superview ?? panel.contentView)?.layer { walkLayer(root) }
        let top = classes.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        return "views=\(views) glassViews=\(glass) glassContainers=\(glassContainers) visualEffectViews=\(vev) layers=\(layers) backdropLayers=\(backdrops)\n\(top)"
    }

    private func renderPanel(_ panel: NSPanel, to spec: String) -> String {
        // spec: "<path> [bgHex]" — draws the view tree (drawRect-based content) over a flat background.
        let parts = spec.split(separator: " ").map(String.init)
        guard let path = parts.first, let root = panel.contentView else { return "err args" }
        let bgHex = parts.count > 1 ? UInt32(parts[1], radix: 16) ?? 0x808080 : 0x808080
        root.layoutSubtreeIfNeeded()
        guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return "err rep" }
        root.cacheDisplay(in: root.bounds, to: rep)
        let size = root.bounds.size
        let out = NSImage(size: size)
        out.lockFocus()
        NSColor(srgbRed: CGFloat((bgHex >> 16) & 0xFF) / 255, green: CGFloat((bgHex >> 8) & 0xFF) / 255, blue: CGFloat(bgHex & 0xFF) / 255, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        rep.draw(in: NSRect(origin: .zero, size: size))
        out.unlockFocus()
        guard let tiff = out.tiffRepresentation, let bmp = NSBitmapImageRep(data: tiff),
              let png = bmp.representation(using: .png, properties: [:]) else { return "err png" }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { return "err write \(error)" }
        return "ok \(rep.pixelsWide)x\(rep.pixelsHigh)"
    }
}

/// Device-clocked main mixer evidence only; this is not a measurement at the speakers.
private final class HoverPCMProbe: Sendable {
    private let start = Atomic<UInt64>(0)
    private let onset = Atomic<UInt64>(0)
    private let delivered = Atomic<UInt64>(0)

    func arm() {
        start.store(0, ordering: .releasing)
        onset.store(0, ordering: .relaxed)
        start.store(mach_absolute_time(), ordering: .releasing)
    }

    func record(_ pcm: AVAudioPCMBuffer, time: AVAudioTime) {
        let began = start.load(ordering: .acquiring)
        guard began > 0, onset.load(ordering: .relaxed) == 0, time.isHostTimeValid,
              pcm.format.channelCount == 2, pcm.stride == 1,
              let channels = pcm.floatChannelData else { return }
        let left = channels[0]
        let right = channels[1]
        let callbackTime = mach_absolute_time()
        for frame in 0..<Int(pcm.frameLength) where max(abs(left[frame]), abs(right[frame])) >= 0.00001 {
            let hostTime = time.hostTime + AVAudioTime.hostTime(forSeconds: Double(frame) / pcm.format.sampleRate)
            guard start.load(ordering: .acquiring) == began else { return }
            delivered.store(callbackTime, ordering: .relaxed)
            onset.store(hostTime, ordering: .releasing)
            return
        }
    }

    func result() -> String {
        let sampleTime = onset.load(ordering: .acquiring)
        guard sampleTime > 0 else { return "pending" }
        let began = start.load(ordering: .acquiring)
        guard sampleTime >= began else { return "err PCM timestamp before hover" }
        let render = AVAudioTime.seconds(forHostTime: sampleTime - began) * 1000
        let callback = AVAudioTime.seconds(forHostTime: delivered.load(ordering: .relaxed) - began) * 1000
        return String(format: "ok mixer_ms=%.3f callback_ms=%.3f", render, callback)
    }
}
#endif
