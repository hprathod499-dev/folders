import AppKit
import Quartz
import ServiceManagement
import SwiftUI

@main
struct MyMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var app = AppState.shared

    var body: some Scene {
        Window("Folders", id: "main") {
            ContentView()
                .environmentObject(app)
                .frame(minWidth: 900, minHeight: 520)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands { AppCommands(app: app, prefs: Prefs.shared, ops: FileOps.shared) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var testedWindow: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        Prefs.shared.applyAppearance()
        NSApp.activate(ignoringOtherApps: true)
        let env = ProcessInfo.processInfo.environment
        if let dir = env["MYMAC_SELFTEST"] {
            Task { await SelfTest.run(in: URL(fileURLWithPath: dir)) }
        } else {
            debugSnapshotIfRequested(env)
            testMinimizeIfRequested(env)
            if env["MYMAC_SNAPSHOT"] == nil && env["MYMAC_TEST_MINIMIZE"] == nil {
                LoginItem.registerOnce()
                FinderControl.startIfEnabled()
            }
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // "Show in Finder" / "Reveal" from other apps (Telegram, browsers, …) and Folders' own
        // Show in Finder arrive as this Apple event when Folders is the Mac's file viewer.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleReveal(_:withReplyEvent:)),
            forEventClass: AEEventClass(kAEMiscStandards), andEventID: AEEventID(kAEMakeObjectsVisible))
        // Anything else (more specific handlers, like AppKit's own open/quit, still win).
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleAnyEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(typeWildCard), andEventID: AEEventID(typeWildCard))
    }

    /// Folders sent by macOS (e.g. opened from another app or Terminal) open in Folders;
    /// a file opens its folder with the file selected.
    func application(_ sender: NSApplication, open urls: [URL]) {
        EventLog.write("open \(urls.map(\.path))")
        MainActor.assumeIsolated {
            Self.show(urls.map { FileBrowser.isFolder($0) ? ($0, []) : ($0.deletingLastPathComponent(), [$0]) })
        }
    }

    /// Reveal: opens the folder each file is in, with the files selected (like Finder).
    @objc func handleReveal(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        let urls = Self.fileURLs(in: event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        let sender = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))
        EventLog.write("reveal \(urls.map(\.path)) from pid \(sender?.int32Value ?? 0) raw=\(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.description.prefix(300) ?? "nil")")
        MainActor.assumeIsolated {
            guard !urls.isEmpty else { WindowActions.show(); return }
            Self.show(urls.map { ($0.deletingLastPathComponent(), [$0]) })
        }
    }

    /// Every Apple event Folders doesn't otherwise handle is logged, to see what other apps send.
    @objc func handleAnyEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        EventLog.write("event \(Self.fourCC(event.eventClass))/\(Self.fourCC(event.eventID)) \(event.description.prefix(400))")
    }

    static func fourCC(_ code: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, encoding: .macOSRoman) ?? "\(code)"
    }

    /// File URLs from an Apple event's list (URLs, aliases or paths).
    static func fileURLs(in descriptor: NSAppleEventDescriptor?) -> [URL] {
        guard let descriptor else { return [] }
        if descriptor.descriptorType == DescType(typeAEList) {
            guard descriptor.numberOfItems > 0 else { return [] }
            return (1...descriptor.numberOfItems).flatMap { fileURLs(in: descriptor.atIndex($0)) }
        }
        if let url = descriptor.fileURLValue { return [url] }
        if let url = descriptor.coerce(toDescriptorType: DescType(typeFileURL))?.fileURLValue { return [url] }
        if let path = descriptor.stringValue, path.hasPrefix("/") { return [URL(fileURLWithPath: path)] }
        return []
    }

    /// Opens each folder (reusing a tab already showing it, or the untouched start tab),
    /// selects the given items in it, and brings the window forward.
    @MainActor static func show(_ targets: [(folder: URL, select: [URL])]) {
        let app = AppState.shared
        // One tab per folder, keeping the order they came in.
        var folders: [URL] = []
        var picks: [URL: [URL]] = [:]
        for (folder, select) in targets {
            let key = folder.normalizedFolder
            if picks[key] == nil { folders.append(key); picks[key] = [] }
            picks[key]! += select
        }
        for (i, folder) in folders.enumerated() {
            if let open = app.tabs.first(where: { $0.currentURL == folder }) {
                app.select(open)
                open.reload()
            } else if i == 0, app.tabs.count == 1, app.current.location == .home, !app.current.canGoBack {
                app.current.go(to: .folder(folder))
            } else {
                app.newTab(.folder(folder))
            }
            if let select = picks[folder], !select.isEmpty { app.current.select(paths: select.map(\.path)) }
        }
        WindowActions.show()
        NSApp.activate(ignoringOtherApps: true)
    }

    // The app delegate is at the end of the responder chain, so it owns the Quick Look panel.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = QuickLook.shared
            panel.delegate = QuickLook.shared
        }
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {}

    /// Folders keeps running when its window is closed (like Finder); ⌘Q quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon, or opening Folders again, brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { WindowActions.show() }
        return true
    }

    /// MYMAC_TEST_MINIMIZE=probe: tries each way of minimizing a normal window and reports which works.
    private func testMinimizeIfRequested(_ env: [String: String]) {
        guard env["MYMAC_TEST_MINIMIZE"] != nil else { return }
        for name in [NSWindow.willMiniaturizeNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                let w = note.object as? NSWindow
                print("MINIMIZE event \(name.rawValue) \(w.map { String(describing: type(of: $0)) } ?? "") mini=\(w?.isMiniaturized ?? false) visible=\(w?.isVisible ?? false)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if let w = WindowActions.mainWindow, w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        }
        let tries: [(String, @MainActor (NSWindow) -> Void)] = [
            ("WindowActions.minimize", { _ in WindowActions.minimize() }),
            ("WindowActions.minimize again", { _ in WindowActions.minimize() }),
        ]
        for (i, attempt) in tries.enumerated() {
            let t = 5.0 + Double(i) * 4.0
            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                guard let w = WindowActions.mainWindow ?? AppDelegate.testedWindow else { print("MINIMIZE no window"); return }
                AppDelegate.testedWindow = w
                let button = w.standardWindowButton(.miniaturizeButton)
                print("MINIMIZE try \(attempt.0): active=\(NSApp.isActive) key=\(w.isKeyWindow) main=\(w.isMainWindow) full=\(w.styleMask.contains(.fullScreen)) behavior=\(w.collectionBehavior.rawValue) level=\(w.level.rawValue) style=\(String(w.styleMask.rawValue, radix: 16)) miniaturizable=\(w.styleMask.contains(.miniaturizable)) button=\(button == nil ? "none" : "hidden:\(button!.isHidden) enabled:\(button!.isEnabled)") class=\(type(of: w)) delegate=\(w.delegate.map { String(describing: type(of: $0)) } ?? "nil") isMiniaturizable=\(w.isMiniaturizable) sheet=\(w.attachedSheet != nil) children=\(w.childWindows?.count ?? 0) modal=\(NSApp.modalWindow != nil) parent=\(w.parent != nil) allWindows=\(NSApp.windows.map { "\(type(of: $0)):\($0.isVisible ? "v" : "-")" })")
                attempt.1(w)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + t + 2.2) {
                let w = AppDelegate.testedWindow
                let gone = w?.isMiniaturized == true || NSApp.isHidden
                print("MINIMIZE result \(attempt.0): \(gone ? "WORKS" : "no") (minimized=\(w?.isMiniaturized ?? false) appHidden=\(NSApp.isHidden)) visible=\(w?.isVisible ?? false) windows=\(NSApp.windows.map { "\(type(of: $0)):\($0.isVisible ? "v" : "-")\($0.isMiniaturized ? "m" : "")" })")
                w?.deminiaturize(nil)
                NSApp.unhide(nil)
            }
        }
        // Close keeps the app running; the Dock icon brings the window back with its tabs.
        let closeAt = 5.0 + Double(tries.count) * 4.0 + 1
        DispatchQueue.main.asyncAfter(deadline: .now() + closeAt) {
            AppState.shared.newTab(.thisMac)
            WindowActions.close()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + closeAt + 1.5) {
            let w = WindowActions.browserWindow
            print("CLOSE result: window hidden=\(w?.isVisible == false) appStillRunning=true terminateAfterLastWindow=\(NSApp.delegate?.applicationShouldTerminateAfterLastWindowClosed?(NSApp) ?? true)")
            _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + closeAt + 3) {
            print("REOPEN result: window visible=\(WindowActions.browserWindow?.isVisible == true) tabs kept=\(AppState.shared.tabs.count >= 2)")
            exit(0)
        }
    }

    /// Development aid: MYMAC_SNAPSHOT=/path.png saves a picture of the window, then quits.
    private func debugSnapshotIfRequested(_ env: [String: String]) {
        guard let output = env["MYMAC_SNAPSHOT"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let browser = AppState.shared.current
            if let theme = env["MYMAC_THEME"], let t = AppTheme(rawValue: theme) { Prefs.shared.theme = t }
            if let start = env["MYMAC_START"] { browser.goTo(path: start) }
            if env["MYMAC_NAVPANE"] != nil { Prefs.shared.showNavPane = true }
            if let tag = env["MYMAC_TAG"] { browser.go(to: tag.isEmpty ? .allTags : .tag(tag)) }
            if let view = env["MYMAC_VIEW"], let mode = ViewMode(rawValue: view) { browser.viewMode = mode }
            if let pane = env["MYMAC_PANE"], let p = SidePane(rawValue: pane) { Prefs.shared.sidePane = p }
            if let query = env["MYMAC_SEARCH"] { browser.searchText = query; browser.updateSearch() }
            if env["MYMAC_SELECT_FIRST"] != nil { browser.moveSelection(by: 1) }
            if env["MYMAC_PROPERTIES"] != nil { browser.showProperties(browser.selection) }
        }
        // MYMAC_RIGHTCLICK="x,y" (from the window's top-left) sends a real right-click there;
        // MYMAC_SUBMENU=n then opens the flyout of the n-th line.
        if let spot = env["MYMAC_RIGHTCLICK"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                let parts = spot.split(separator: ",").compactMap { Double($0) }
                guard parts.count == 2, let window = NSApp.windows.first(where: { $0.isVisible && !($0 is MenuPanel) }),
                      let view = window.contentView else { return }
                let local = NSPoint(x: parts[0], y: view.isFlipped ? parts[1] : view.bounds.height - parts[1])
                let inWindow = view.convert(local, to: nil)
                if let event = NSEvent.mouseEvent(with: .rightMouseDown, location: inWindow, modifierFlags: [],
                                                  timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 1, pressure: 1) {
                    let consumed = RightClickTargets.shared.handle(event) == nil
                    print("RIGHTCLICK consumed=\(consumed) open=\(WinMenu.shared.isOpen) lines=\(WinMenu.shared.root.map(\.title))")
                }
                if let n = env["MYMAC_SUBMENU"].flatMap(Int.init), WinMenu.shared.root.indices.contains(n) {
                    let entries = WinMenu.shared.root
                    WinMenu.shared.hover(entries[n], y: 4 + entries[..<n].reduce(0) { $0 + $1.height })
                    WinMenu.shared.freezeFlyout = true
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            let windows = NSApp.windows.filter(\.isVisible).sorted { $0.frame.width > $1.frame.width }
            for (i, window) in windows.prefix(2).enumerated() {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                let path = i == 0 ? output : output.replacingOccurrences(of: ".png", with: "-sheet.png")
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            if let panel = NSApp.windows.first(where: { $0 is MenuPanel && $0.isVisible }), let view = panel.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: output.replacingOccurrences(of: ".png", with: "-menu.png")))
            }
            if let sheet = NSApp.windows.first(where: { $0.isSheet }), let view = sheet.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: output.replacingOccurrences(of: ".png", with: "-sheet.png")))
            }
            exit(0)
        }
    }
}

/// "Open Folders when you log in" (Login Items). Turned on once on first launch; changeable in Folder Options.
@MainActor
enum LoginItem {
    static var isOn: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            FileOps.shared.errorMessage = "Couldn't change the login setting: \(error.localizedDescription)"
        }
    }

    static func registerOnce() {
        let key = "loginItemOffered"
        guard !AppDefaults.store.bool(forKey: key) else { return }
        AppDefaults.store.set(true, forKey: key)
        try? SMAppService.mainApp.register()
    }
}

/// Menu bar commands with Windows-style shortcuts (Ctrl → ⌘).
struct AppCommands: Commands {
    @ObservedObject var app: AppState
    @ObservedObject var prefs: Prefs
    @ObservedObject var ops: FileOps
    private var browser: FileBrowser { app.current }

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Folder Options…") { OptionsWindow.show() }
                .keyboardShortcut(",")
        }

        CommandGroup(replacing: .newItem) {
            Button("New Tab") { app.newTab() }
                .keyboardShortcut("t")
            Button("New Folder") { browser.create(.folder) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(browser.currentURL == nil)
            Button("New Text Document") { browser.create(.text) }
                .disabled(browser.currentURL == nil)
            Divider()
            Button("Open") { browser.openSelection() }
                .keyboardShortcut("o")
                .disabled(browser.selection.isEmpty)
            Button("Open in New Tab") {
                for url in browser.selection where FileBrowser.isFolder(url) { app.newTab(.folder(url)) }
            }
            .disabled(browser.selection.isEmpty)
        }

        // Window › Minimize (⌘M) uses the same fix as the minimize button.
        CommandGroup(replacing: .windowSize) {
            Button("Minimize") { WindowActions.minimize() }
                .keyboardShortcut("m")
            Button("Full Screen") { WindowActions.mainWindow?.toggleFullScreen(nil) }
        }

        CommandGroup(replacing: .saveItem) {
            Button("Close Tab") { app.closeCurrent() }
                .keyboardShortcut("w")
        }

        CommandGroup(replacing: .undoRedo) {
            Button(ops.undoTitle ?? "Undo") {
                textEdit(Selector(("undo:"))) { browser.undo() }
            }
            .keyboardShortcut("z")
        }

        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { textEdit(#selector(NSText.cut(_:))) { browser.copy(browser.selection, cut: true) } }
                .keyboardShortcut("x")
            Button("Copy") { textEdit(#selector(NSText.copy(_:))) { browser.copy(browser.selection) } }
                .keyboardShortcut("c")
            Button("Paste") { textEdit(#selector(NSText.paste(_:))) { browser.paste() } }
                .keyboardShortcut("v")
            Button("Copy as Path") { browser.copyPath(browser.selection.isEmpty ? Set(browser.currentURL.map { [$0] } ?? []) : browser.selection) }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Divider()
            Button("Select All") { textEdit(#selector(NSText.selectAll(_:))) { browser.selectAll() } }
                .keyboardShortcut("a")
            Button("Select None") { browser.selectNone() }
            Button("Invert Selection") { browser.invertSelection() }
            Divider()
            Button("Rename") {
                if let url = browser.selection.first { browser.beginRename(url) }
            }
            .disabled(browser.selection.count != 1)
            Button("Delete") {
                textEdit(#selector(NSResponder.deleteToBeginningOfLine(_:))) { browser.requestTrash(browser.selection) }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            Button("Delete Permanently…") { browser.requestPermanentDelete(browser.selection) }
                .keyboardShortcut(.delete, modifiers: [.command, .option])
            Divider()
            Button("Compress to ZIP File") { browser.compress(browser.selection) }
                .disabled(browser.selection.isEmpty)
            Button("Extract All") {
                if let zip = browser.selection.first(where: { $0.pathExtension.lowercased() == "zip" }) { browser.extract(zip) }
            }
            .disabled(!browser.selection.contains { $0.pathExtension.lowercased() == "zip" })
            Divider()
            Button("Properties") { browser.showProperties(browser.selection) }
                .keyboardShortcut("i")
        }

        CommandGroup(after: .toolbar) {
            ForEach(Array(ViewMode.allCases.enumerated()), id: \.element) { index, mode in
                Button(mode.title) { browser.viewMode = mode }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .shift])
            }
            Divider()
            Toggle("Compact View", isOn: $prefs.compact)
            Toggle("Navigation Pane", isOn: $prefs.showNavPane)
            Toggle("Details Pane", isOn: Binding(get: { prefs.sidePane == .details },
                                                 set: { prefs.sidePane = $0 ? .details : .none }))
                .keyboardShortcut("p", modifiers: [.option, .shift])
            Toggle("Preview Pane", isOn: Binding(get: { prefs.sidePane == .preview },
                                                 set: { prefs.sidePane = $0 ? .preview : .none }))
                .keyboardShortcut("p", modifiers: [.option])
            Toggle("Item Check Boxes", isOn: $prefs.showCheckboxes)
            Toggle("File Name Extensions", isOn: $prefs.showExtensions)
            Toggle("Hidden Items", isOn: $prefs.showHidden)
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Picker("Theme", selection: $prefs.theme) {
                ForEach(AppTheme.allCases) { Text($0.title).tag($0) }
            }
            Picker("Customise", selection: $prefs.accent) {
                ForEach(AccentColor.allCases) { Text($0 == .green ? "Green (default)" : $0.title).tag($0) }
            }
            Divider()
            Button("Next Tab") { app.selectNext(1) }
                .keyboardShortcut(.tab, modifiers: .control)
            Button("Previous Tab") { app.selectNext(-1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
            ForEach(1..<10) { n in
                Button("Tab \(n)") { app.select(index: n == 9 ? app.tabs.count - 1 : n - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
            Divider()
        }

        CommandMenu("Go") {
            Button("Back") { browser.goBack() }
                .keyboardShortcut("[")
                .disabled(!browser.canGoBack)
            Button("Forward") { browser.goForward() }
                .keyboardShortcut("]")
                .disabled(!browser.canGoForward)
            Button("Up") { browser.goUp() }
                .keyboardShortcut(.upArrow)
                .disabled(!browser.canGoUp)
            Divider()
            Button("Home") { browser.go(to: .home) }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Gallery") { browser.go(to: .gallery) }
            Button("This Mac") { browser.go(to: .thisMac) }
            ForEach(Place.standard) { place in
                Button(place.name) { browser.go(to: .folder(place.url)) }
            }
            Divider()
            Button("Address Bar") { browser.focusRequest = .address }
                .keyboardShortcut("l")
            Button("Search") { browser.focusRequest = .search }
                .keyboardShortcut("f")
            Button("Search ") { browser.focusRequest = .search }
                .keyboardShortcut("e")
            Divider()
            Button("Refresh") { browser.reload() }
                .keyboardShortcut("r")
        }
    }

    /// When a text field is being edited, let ⌘C/⌘V etc. work on its text instead of on files.
    private func textEdit(_ selector: Selector, otherwise action: () -> Void) {
        if NSApp.keyWindow?.firstResponder is NSText {
            NSApp.sendAction(selector, to: nil, from: nil)
        } else {
            action()
        }
    }
}
