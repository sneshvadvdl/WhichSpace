import AppKit
import os.log

// MARK: - Model

/// A saved arrangement of application windows across Spaces.
struct WindowLayout: Codable, Equatable {
    struct Window: Codable, Equatable {
        let bundleIdentifier: String
        let appName: String
        let appPath: String?
        let title: String?
        /// Global top-left coordinates, as both the window list and
        /// Accessibility report them
        let frame: CGRect
        /// CGS Space UUID, which survives reordering and logins
        let spaceUUID: String?
        /// Global Desktop number at save time, used when the UUID is gone
        let desktopNumber: Int?
        let isFullscreen: Bool
    }

    var version = 1
    let name: String
    let savedAt: Date
    let windows: [Window]
}

struct LayoutRestoreSummary: Equatable {
    var restored = 0
    var missing: [String] = []
    var notMoved: [String] = []

    var description: String {
        var parts = ["Restored \(restored) window\(restored == 1 ? "" : "s")."]
        if !missing.isEmpty {
            parts.append("Not found: \(missing.joined(separator: ", ")).")
        }
        if !notMoved.isEmpty {
            parts.append("Could not place: \(notMoved.joined(separator: ", ")).")
        }
        return parts.joined(separator: " ")
    }
}

enum WindowLayoutError: LocalizedError {
    case invalidName
    case notFound(String)
    case noWindows
    case accessibilityNotTrusted

    var errorDescription: String? {
        switch self {
        case .invalidName:
            "A layout needs a name."
        case let .notFound(name):
            "There is no saved layout named “\(name)”."
        case .noWindows:
            "There are no windows to save."
        case .accessibilityNotTrusted:
            "WhichSpace needs Accessibility access to resize windows."
        }
    }
}

// MARK: - Store

/// Layouts live as one JSON file each, so they can be copied or edited by hand.
enum WindowLayoutStore {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("WhichSpace/Layouts", isDirectory: true)
    }

    static func fileURL(for name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent(safe).appendingPathExtension("json")
    }

    static func names() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { try? load(url: $0).name }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func save(_ layout: WindowLayout) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(layout).write(to: fileURL(for: layout.name), options: .atomic)
    }

    static func load(named name: String) throws -> WindowLayout {
        let url = fileURL(for: name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WindowLayoutError.notFound(name)
        }
        return try load(url: url)
    }

    static func delete(named name: String) throws {
        let url = fileURL(for: name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WindowLayoutError.notFound(name)
        }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    private static func load(url: URL) throws -> WindowLayout {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WindowLayout.self, from: Data(contentsOf: url))
    }
}

// MARK: - Live Windows

/// A window of a regular application as the window server currently sees it.
struct LiveWindow {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
    let spaceIDs: [Int]
    var title: String?
}

@MainActor
enum WindowLayoutManager {
    private static let logger = Logger(subsystem: "io.gechr.WhichSpace", category: "Layouts")
    private static let messagingTimeout: Float = 0.5
    private static let minimumSide: CGFloat = 40

    // MARK: Save

    static func capture(name: String, appState: AppState) throws -> WindowLayout {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WindowLayoutError.invalidName
        }
        let entries = appState.allDisplaysSpaceInfo.flatMap(\.entries)
        let entriesByID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let desktopNumbers = Dictionary(
            appState.globalDesktopEntries.enumerated().map { ($0.element.entry.id, $0.offset + 1) },
            uniquingKeysWith: { first, _ in first }
        )

        let apps = regularApplications()
        var windows: [WindowLayout.Window] = []
        for (pid, app) in apps {
            guard let bundleID = app.bundleIdentifier else {
                continue
            }
            let axInfo = accessibilityWindows(pid: pid)
            for live in liveWindows(pid: pid) {
                // Sticky windows sit on every Space, and windows on no known
                // Space are helpers or hidden, so only single-Space ones count
                let known = live.spaceIDs.filter { entriesByID[$0] != nil }
                guard known.count == 1, let entry = entriesByID[known[0]] else {
                    continue
                }
                if axInfo[live.id]?.minimized == true {
                    continue
                }
                windows.append(.init(
                    bundleIdentifier: bundleID,
                    appName: app.localizedName ?? bundleID,
                    appPath: app.bundleURL?.path,
                    title: axInfo[live.id]?.title,
                    frame: live.frame,
                    spaceUUID: entry.uuid.flatMap { $0.isEmpty ? nil : $0 },
                    desktopNumber: desktopNumbers[entry.id],
                    isFullscreen: entry.regularIndex == nil
                ))
            }
        }
        guard !windows.isEmpty else {
            throw WindowLayoutError.noWindows
        }
        logger.info("layout: captured \(windows.count) windows for \(trimmed, privacy: .public)")
        return WindowLayout(name: trimmed, savedAt: Date(), windows: windows)
    }

    static func save(name: String, appState: AppState) throws -> Int {
        let layout = try capture(name: name, appState: appState)
        try WindowLayoutStore.save(layout)
        return layout.windows.count
    }

    // MARK: Restore

    static func restore(name: String, appState: AppState) async throws -> LayoutRestoreSummary {
        let layout = try WindowLayoutStore.load(named: name)
        guard AXIsProcessTrusted() else {
            throw WindowLayoutError.accessibilityNotTrusted
        }
        var summary = LayoutRestoreSummary()
        let byApp = Dictionary(grouping: layout.windows, by: \.bundleIdentifier)
        for bundleID in orderedKeys(layout.windows) {
            guard let saved = byApp[bundleID] else {
                continue
            }
            await restoreApp(bundleID: bundleID, saved: saved, appState: appState, summary: &summary)
        }
        logger.info("layout: restored \(summary.restored) for \(name, privacy: .public)")
        return summary
    }

    private static func orderedKeys(_ windows: [WindowLayout.Window]) -> [String] {
        var seen = Set<String>()
        return windows.map(\.bundleIdentifier).filter { seen.insert($0).inserted }
    }

    private static func restoreApp(
        bundleID: String,
        saved: [WindowLayout.Window],
        appState: AppState,
        summary: inout LayoutRestoreSummary
    ) async {
        let appName = saved[0].appName
        guard let pid = await runningOrLaunched(bundleID: bundleID, path: saved[0].appPath) else {
            summary.missing.append(appName)
            return
        }
        // Freshly launched apps open their windows over a few seconds
        var live = liveWindows(pid: pid)
        var waited = Duration.zero
        while live.count < saved.count, waited < .seconds(8) {
            try? await Task.sleep(for: .milliseconds(250))
            waited += .milliseconds(250)
            live = liveWindows(pid: pid)
        }
        let axInfo = accessibilityWindows(pid: pid)
        for index in live.indices {
            live[index].title = axInfo[live[index].id]?.title
        }

        let fullscreenIDs = Set(
            appState.allDisplaysSpaceInfo.flatMap(\.entries).filter { $0.regularIndex == nil }.map(\.id)
        )

        var available = live
        var pairs: [(WindowLayout.Window, LiveWindow)] = []
        var unmatched: [WindowLayout.Window] = []
        // Exact titles first, so a renamed sibling only takes what is left
        for window in saved {
            if let title = window.title, !title.isEmpty,
               let index = available.firstIndex(where: { $0.title == title })
            {
                pairs.append((window, available.remove(at: index)))
            } else {
                unmatched.append(window)
            }
        }
        for window in unmatched {
            guard !available.isEmpty else {
                summary.missing.append(window.title.map { "\(appName) – \($0)" } ?? appName)
                continue
            }
            pairs.append((window, available.removeFirst()))
        }

        for (window, target) in pairs {
            let label = window.title.map { "\(appName) – \($0)" } ?? appName
            if window.isFullscreen || target.spaceIDs.contains(where: fullscreenIDs.contains) {
                // Fullscreen Spaces are recreated by macOS, never placed
                summary.notMoved.append(label)
                continue
            }
            let element = axInfo[target.id]?.element
            if let element {
                setFrame(window.frame, of: element)
            }
            var placed = true
            if let spaceID = resolveSpaceID(for: window, appState: appState), !target.spaceIDs.contains(spaceID) {
                placed = await move(windowID: target.id, to: spaceID)
            }
            if let element {
                setFrame(window.frame, of: element)
            } else if placed {
                // Accessibility only lists windows on visible Spaces, so a
                // window that arrived from elsewhere is sized once it shows
                await setFrameWhenVisible(window.frame, windowID: target.id, pid: pid)
            }
            if placed {
                summary.restored += 1
            } else {
                summary.notMoved.append(label)
            }
        }
    }

    private static func resolveSpaceID(for window: WindowLayout.Window, appState: AppState) -> Int? {
        let desktops = appState.globalDesktopEntries
        if let uuid = window.spaceUUID, let match = desktops.first(where: { $0.entry.uuid == uuid }) {
            return match.entry.id
        }
        if let number = window.desktopNumber, number >= 1, number <= desktops.count {
            return desktops[number - 1].entry.id
        }
        return nil
    }

    private static func move(windowID: CGWindowID, to spaceID: Int) async -> Bool {
        let mover = SkyLightWindowMover()
        for backend in SpaceWindowMover.permittedBackends where mover.isAvailable(backend) {
            guard mover.perform(backend, windowID: windowID, spaceID: spaceID) else {
                continue
            }
            for _ in 0 ..< 40 {
                if mover.spaceIDs(forWindow: windowID).contains(spaceID) {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        logger.info("layout: could not move wid=\(windowID) to \(spaceID)")
        return false
    }

    private static func runningOrLaunched(bundleID: String, path: String?) async -> pid_t? {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            return app.processIdentifier
        }
        let url = path.map { URL(fileURLWithPath: $0) }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        guard let url else {
            return nil
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        return try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration).processIdentifier
    }

    // MARK: Window Server

    private static func regularApplications() -> [(pid_t, NSRunningApplication)] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID }
            .map { ($0.processIdentifier, $0) }
    }

    static func liveWindows(pid: pid_t) -> [LiveWindow] {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        let mover = SkyLightWindowMover()
        return list.compactMap { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= minimumSide, bounds.height >= minimumSide
            else {
                return nil
            }
            let spaces = mover.spaceIDs(forWindow: id)
            guard !spaces.isEmpty else {
                return nil
            }
            return LiveWindow(id: id, pid: pid, frame: bounds, spaceIDs: spaces)
        }
    }

    // MARK: Accessibility

    private struct AXWindowInfo {
        let element: AXUIElement
        let title: String?
        let minimized: Bool
    }

    private static func accessibilityWindows(pid: pid_t) -> [CGWindowID: AXWindowInfo] {
        guard AXIsProcessTrusted() else {
            return [:]
        }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, messagingTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement]
        else {
            return [:]
        }
        var result: [CGWindowID: AXWindowInfo] = [:]
        for element in elements {
            AXUIElementSetMessagingTimeout(element, messagingTimeout)
            var windowID = CGWindowID(0)
            guard _AXUIElementGetWindow(element, &windowID) == .success else {
                continue
            }
            var title: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &title)
            var minimized: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &minimized)
            result[windowID] = AXWindowInfo(
                element: element,
                title: title as? String,
                minimized: minimized as? Bool ?? false
            )
        }
        return result
    }

    private static func setFrameWhenVisible(_ frame: CGRect, windowID: CGWindowID, pid: pid_t) async {
        for _ in 0 ..< 20 {
            if let element = accessibilityWindows(pid: pid)[windowID]?.element {
                setFrame(frame, of: element)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func setFrame(_ frame: CGRect, of element: AXUIElement) {
        var origin = frame.origin
        var size = frame.size
        // Position, then size, then position again: a window clamped by the
        // screen edge at its old origin only takes the full size once moved
        if let position = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
        }
        if let sizeValue = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeValue)
        }
        if let position = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
        }
    }
}

// MARK: - Menu

/// The Layouts submenu, rebuilt each time it opens so it lists the saved files.
@MainActor
final class WindowLayoutMenuController: NSObject, NSMenuDelegate {
    static let shared = WindowLayoutMenuController()

    func makeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Layouts", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: nil)
        let submenu = NSMenu(title: "Layouts")
        submenu.delegate = self
        item.submenu = submenu
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let saveItem = NSMenuItem(title: "Save Current Layout…", action: #selector(saveLayout), keyEquivalent: "")
        saveItem.target = self
        menu.addItem(saveItem)

        let names = WindowLayoutStore.names()
        menu.addItem(.separator())
        if names.isEmpty {
            let empty = NSMenuItem(title: "No Saved Layouts", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            let header = NSMenuItem(title: "Restore", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for name in names {
                let item = NSMenuItem(title: name, action: #selector(restoreLayout(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = name
                item.indentationLevel = 1
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let deleteItem = NSMenuItem(title: "Delete", action: nil, keyEquivalent: "")
            let deleteMenu = NSMenu()
            for name in names {
                let item = NSMenuItem(title: name, action: #selector(deleteLayout(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = name
                deleteMenu.addItem(item)
            }
            deleteItem.submenu = deleteMenu
            menu.addItem(deleteItem)
        }
        menu.addItem(.separator())
        let folderItem = NSMenuItem(title: "Show Layouts Folder", action: #selector(showFolder), keyEquivalent: "")
        folderItem.target = self
        menu.addItem(folderItem)
    }

    @objc private func saveLayout() {
        let alert = NSAlert()
        alert.messageText = "Save Current Layout"
        alert.informativeText = "Saves which window is on which Space, and its size and position."
        alert.useSmallAppIcon()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Layout name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runActivatedModal() == .alertFirstButtonReturn else {
            return
        }
        let name = field.stringValue
        if WindowLayoutStore.names().contains(name.trimmingCharacters(in: .whitespacesAndNewlines)) {
            let confirm = InfoAlert(
                message: "Replace “\(name)”?",
                detail: "A layout with this name already exists.",
                primaryButtonTitle: "Replace",
                dismissButtonTitle: "Cancel"
            )
            guard confirm.runModal() else {
                return
            }
        }
        do {
            let count = try WindowLayoutManager.save(name: name, appState: AppEnvironment.shared.appState)
            showResult("Saved “\(name)”", "\(count) window\(count == 1 ? "" : "s") recorded.")
        } catch {
            showResult("Could not save layout", error.localizedDescription)
        }
    }

    @objc private func restoreLayout(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else {
            return
        }
        Task { @MainActor in
            do {
                let summary = try await WindowLayoutManager.restore(
                    name: name, appState: AppEnvironment.shared.appState
                )
                if !summary.missing.isEmpty || !summary.notMoved.isEmpty {
                    showResult("Restored “\(name)”", summary.description)
                }
            } catch {
                showResult("Could not restore layout", error.localizedDescription)
            }
        }
    }

    @objc private func deleteLayout(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else {
            return
        }
        do {
            try WindowLayoutStore.delete(named: name)
        } catch {
            showResult("Could not delete layout", error.localizedDescription)
        }
    }

    @objc private func showFolder() {
        try? FileManager.default.createDirectory(at: WindowLayoutStore.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(WindowLayoutStore.directory)
    }

    private func showResult(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.useSmallAppIcon()
        alert.addButton(withTitle: Localization.buttonOK)
        alert.runActivatedModal()
    }
}

// MARK: - AppleScript

/// `tell application "WhichSpace" to save layout "Work"`
final class SaveLayoutCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let name = directParameter as? String else {
            scriptErrorNumber = errOSACantAssign
            scriptErrorString = WindowLayoutError.invalidName.localizedDescription
            return nil
        }
        do {
            return try MainActor.assumeIsolated {
                try WindowLayoutManager.save(name: name, appState: AppEnvironment.shared.appState)
            }
        } catch {
            scriptErrorNumber = errOSACantAssign
            scriptErrorString = error.localizedDescription
            return nil
        }
    }
}

/// `tell application "WhichSpace" to restore layout "Work"`
final class RestoreLayoutCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let name = directParameter as? String else {
            scriptErrorNumber = errOSACantAssign
            scriptErrorString = WindowLayoutError.invalidName.localizedDescription
            return nil
        }
        suspendExecution()
        nonisolated(unsafe) let command = self
        Task { @MainActor in
            var result: String?
            do {
                result = try await WindowLayoutManager.restore(
                    name: name, appState: AppEnvironment.shared.appState
                ).description
            } catch {
                command.scriptErrorNumber = errOSACantAssign
                command.scriptErrorString = error.localizedDescription
            }
            command.resumeExecution(withResult: result)
        }
        return nil
    }
}

/// `tell application "WhichSpace" to list layouts`
final class ListLayoutsCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        WindowLayoutStore.names()
    }
}
