import AppKit
import Foundation
import SQLite3
import os

/// Brave's open tabs, bookmarks and history, answered as launcher rows at the top level.
///
/// Tabs come from Brave's AppleScript dictionary, and only while Brave runs, so a search never
/// launches it. Bookmarks and history are read from every profile's files: `Bookmarks` is JSON, and
/// `History` is SQLite that Brave keeps locked, so a copy is read. Everything is cached and reloaded
/// in the background when the palette asks again after `staleAfter`; a search itself never blocks.
@MainActor
@Observable
final class BraveIndex {
    static let shared = BraveIndex()
    nonisolated private static let log = Logger(subsystem: "com.tinycast", category: "BraveSearch")

    nonisolated static let bundleID = "com.brave.Browser"
    static let entryPrefix = "brave:"

    struct Item: Sendable, Hashable {
        enum Source: Int, Sendable { case tab, bookmark, history }
        let source: Source
        let title: String
        let url: String
        /// Tabs only: Brave's window and tab ids, for focusing the tab rather than reopening it.
        var windowID: Int = 0
        var tabID: Int = 0
        var visits: Int = 0
        /// Folded title and URL, so matching never re-folds on a keystroke.
        let haystack: String

        init(source: Source, title: String, url: String, windowID: Int = 0, tabID: Int = 0, visits: Int = 0) {
            self.source = source
            self.title = title
            self.url = url
            self.windowID = windowID
            self.tabID = tabID
            self.visits = visits
            haystack = BraveIndex.fold(title + " " + url)
        }
    }

    private(set) var tabs: [Item] = []
    private(set) var saved: [Item] = []
    @ObservationIgnored private var tabsLoadedAt = Date.distantPast
    @ObservationIgnored private var savedLoadedAt = Date.distantPast
    @ObservationIgnored private var loadingTabs = false
    @ObservationIgnored private var loadingSaved = false
    @ObservationIgnored private var itemsByID: [String: Item] = [:]

    private let tabsStaleAfter: TimeInterval = 5
    private let savedStaleAfter: TimeInterval = 60
    private let limit = 8

    var isInstalled: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) != nil }

    // MARK: - Search

    /// Launcher rows for `query`: open tabs first, then bookmarks, then history by visit count.
    func entries(for query: String) -> [AppEntry] {
        let terms = Self.fold(query).split(separator: " ").map(String.init)
        guard terms.joined().count >= 2, isInstalled else { return [] }
        refreshIfStale()
        var seen = Set<String>()
        var hits: [Item] = []
        for item in tabs + saved where hits.count < limit {
            guard terms.allSatisfy(item.haystack.contains), seen.insert(item.url).inserted else { continue }
            hits.append(item)
        }
        return hits.enumerated().map { index, item in entry(for: item, index: index) }
    }

    private func entry(for item: Item, index: Int) -> AppEntry {
        let id = Self.entryPrefix + "\(item.source.rawValue):\(item.url)"
        itemsByID[id] = item
        let host = URL(string: item.url)?.host() ?? item.url
        let source =
            switch item.source {
            case .tab: String(localized: "Tab")
            case .bookmark: String(localized: "Bookmark")
            case .history: String(localized: "History")
            }
        var entry = AppEntry(
            id: id, name: item.title.isEmpty ? host : item.title,
            url: URL(string: item.url) ?? URL(string: "about:blank")!, bundleID: nil, kind: .browser,
            settingsOwner: nil, subtitle: "\(source) · \(host)")
        entry.symbolName =
            switch item.source {
            case .tab: "square.on.square"
            case .bookmark: "bookmark.fill"
            case .history: "clock.arrow.circlepath"
            }
        return entry
    }

    // MARK: - Opening

    func open(_ entry: AppEntry) {
        guard let item = itemsByID[entry.id] else { return }
        if item.source == .tab, focusTab(item) { return }
        guard let url = URL(string: item.url),
            let brave = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID)
        else { return }
        NSWorkspace.shared.open([url], withApplicationAt: brave, configuration: NSWorkspace.OpenConfiguration())
    }

    private func focusTab(_ item: Item) -> Bool {
        let source = """
            tell application id "\(Self.bundleID)"
                set w to window id \(item.windowID)
                set i to 0
                repeat with t in tabs of w
                    set i to i + 1
                    if id of t is \(item.tabID) then
                        set active tab index of w to i
                        exit repeat
                    end if
                end repeat
                set index of w to 1
                activate
            end tell
            """
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil
    }

    // MARK: - Loading

    /// Loads ahead of the first search, so the first query has something to match.
    func prewarm() { if isInstalled { refreshIfStale() } }

    private func refreshIfStale() {
        let now = Date()
        if !loadingTabs, now.timeIntervalSince(tabsLoadedAt) > tabsStaleAfter {
            loadingTabs = true
            Task.detached(priority: .userInitiated) {
                let tabs = Self.loadTabs()
                await MainActor.run {
                    self.tabs = tabs
                    self.tabsLoadedAt = Date()
                    self.loadingTabs = false
                }
            }
        }
        if !loadingSaved, now.timeIntervalSince(savedLoadedAt) > savedStaleAfter {
            loadingSaved = true
            Task.detached(priority: .utility) {
                let saved = Self.loadSaved()
                await MainActor.run {
                    self.saved = saved
                    self.savedLoadedAt = Date()
                    self.loadingSaved = false
                }
            }
        }
    }

    /// Empty unless Brave is running: asking a quit Brave for its tabs would launch it.
    nonisolated private static func loadTabs() -> [Item] {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
            return []
        }
        // One flat list, fields separated by tabs and records by newlines: one Apple Event in all.
        let source = """
            set sep to character id 9
            set nl to character id 10
            set out to ""
            tell application id "\(bundleID)"
                repeat with w in windows
                    set wid to id of w
                    repeat with t in tabs of w
                        set out to out & wid & sep & (id of t) & sep & (URL of t) & sep & (title of t) & nl
                    end repeat
                end repeat
            end tell
            return out
            """
        var error: NSDictionary?
        guard let text = NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue else {
            log.error("tabs failed: \(String(describing: error), privacy: .public)")
            return []
        }
        return text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 4, let window = Int(fields[0]), let tab = Int(fields[1]) else { return nil }
            return Item(source: .tab, title: fields[3], url: fields[2], windowID: window, tabID: tab)
        }
    }

    nonisolated private static func profiles() -> [URL] {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/BraveSoftware/Brave-Browser", directoryHint: .isDirectory)
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: root.path) } catch {
            log.error("profiles: \(error.localizedDescription, privacy: .public) at \(root.path, privacy: .public)")
            return []
        }
        return names.filter { $0 == "Default" || $0.hasPrefix("Profile ") }.sorted()
            .map { root.appending(path: $0, directoryHint: .isDirectory) }
    }

    nonisolated private static func loadSaved() -> [Item] {
        let profiles = profiles()
        let bookmarks = profiles.flatMap { loadBookmarks($0.appending(path: "Bookmarks")) }
        let history = profiles.flatMap { loadHistory($0.appending(path: "History")) }
            .sorted { $0.visits > $1.visits }
        return bookmarks + history
    }

    nonisolated private static func loadBookmarks(_ file: URL) -> [Item] {
        guard let data = try? Data(contentsOf: file),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let roots = json["roots"] as? [String: Any]
        else { return [] }
        var items: [Item] = []
        func walk(_ node: [String: Any]) {
            if node["type"] as? String == "url", let url = node["url"] as? String {
                items.append(Item(source: .bookmark, title: node["name"] as? String ?? "", url: url))
            }
            for child in node["children"] as? [[String: Any]] ?? [] { walk(child) }
        }
        for case let root as [String: Any] in roots.values { walk(root) }
        return items
    }

    /// Brave holds `History` open and locked, so a private copy (with its WAL) is what gets read.
    nonisolated private static func loadHistory(_ file: URL) -> [Item] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return [] }
        let copy = fm.temporaryDirectory.appending(path: "tinycast-brave-\(UUID().uuidString)")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: copy.path + suffix) }
        }
        do {
            try fm.copyItem(at: file, to: copy)
            for suffix in ["-wal", "-shm"] where fm.fileExists(atPath: file.path + suffix) {
                try fm.copyItem(atPath: file.path + suffix, toPath: copy.path + suffix)
            }
        } catch {
            log.error("history copy: \(error.localizedDescription, privacy: .public)")
            return []
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        let sql = """
            SELECT url, title, visit_count FROM urls
            WHERE hidden = 0 AND url NOT LIKE 'chrome%' AND url NOT LIKE 'brave%'
            ORDER BY last_visit_time DESC LIMIT 20000
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            log.error("history query: \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
            return []
        }
        defer { sqlite3_finalize(statement) }
        var items: [Item] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let url = sqlite3_column_text(statement, 0) else { continue }
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            items.append(
                Item(
                    source: .history, title: title, url: String(cString: url),
                    visits: Int(sqlite3_column_int(statement, 2))))
        }
        return items
    }

    nonisolated static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
