import Darwin
import Foundation

// The cleaner's promise is "only things that are safe to delete": caches and logs that are
// rebuilt or downloaded again on demand. The catalog says what that covers, and `Cleaner.clean`
// enforces it again at the moment of removal, so a mistake in one place is caught by the other:
//
// - every root is a fixed path inside the home folder, outside a list of places that are never
//   touched, and must resolve to exactly that path (no symbolic link anywhere along the way);
// - only items a scan produced can be cleaned, and each must still be the same file (same
//   device and inode, not a link) strictly inside its root;
// - links are never followed when sizing or removing, so a link can only ever remove itself;
// - nothing that belongs to a running app is touched.

// MARK: - Catalog

/// A folder, relative to the home folder, whose contents a category may remove.
public struct CleanerRoot: Sendable, Equatable {
    /// Relative to the home folder, e.g. "Library/Caches/pip". Never absolute, never "..".
    public let path: String
    /// Bundle ids that must not be running while this root is cleaned. Helpers and variants
    /// (an id that extends one of these with a dot) count as the same app.
    public let notWhileRunning: [String]

    public init(_ path: String, notWhileRunning: [String] = []) {
        self.path = path
        self.notWhileRunning = notWhileRunning
    }
}

/// What a category takes from its roots.
public enum CleanerSelection: Sendable, Equatable {
    /// Every entry directly inside the root (the root itself stays).
    case everything
    /// Regular files anywhere under the root (a few levels deep) with one of these extensions,
    /// last changed more than `days` ago. Folders are never removed.
    case filesOlderThan(days: Int, extensions: Set<String>)
    /// Entries directly inside the root that are named like a bundle id, not Apple's, not the
    /// app of a running process, and not covered by another category.
    case appCachesNotRunning
}

public struct CleanerCategory: Sendable, Equatable, Identifiable {
    /// Stable: safe to store in settings.
    public let id: String
    public let title: String
    /// One plain sentence saying why removing it is safe.
    public let reason: String
    public let selectedByDefault: Bool
    public let roots: [CleanerRoot]
    public let selection: CleanerSelection

    public init(id: String, title: String, reason: String, selectedByDefault: Bool, roots: [CleanerRoot], selection: CleanerSelection = .everything) {
        self.id = id
        self.title = title
        self.reason = reason
        self.selectedByDefault = selectedByDefault
        self.roots = roots
        self.selection = selection
    }
}

public enum CleanerCatalog {
    /// How old a log or crash report must be before it is offered.
    public static let logAgeDays = 30

    private static let xcode = "com.apple.dt.Xcode"

    public static let builtIn: [CleanerCategory] = [
        CleanerCategory(
            id: "xcode-derived-data", title: "Xcode build data",
            reason: "Xcode rebuilds its intermediate build files and indexes the next time a project is built.",
            selectedByDefault: true,
            roots: [CleanerRoot("Library/Developer/Xcode/DerivedData", notWhileRunning: [xcode])]
        ),
        CleanerCategory(
            id: "xcode-device-support", title: "Xcode device support files",
            reason: "Xcode copies these symbol files from a device again the next time that device is connected for debugging.",
            selectedByDefault: false,
            roots: ["iOS", "watchOS", "tvOS", "visionOS", "macOS"].map {
                CleanerRoot("Library/Developer/Xcode/\($0) DeviceSupport", notWhileRunning: [xcode])
            }
        ),
        CleanerCategory(
            id: "swiftpm-cache", title: "Swift package cache",
            reason: "Swift Package Manager downloads packages again when a project needs them.",
            selectedByDefault: true,
            roots: [CleanerRoot("Library/Caches/org.swift.swiftpm", notWhileRunning: [xcode])]
        ),
        CleanerCategory(
            id: "homebrew-cache", title: "Homebrew downloads",
            reason: "Homebrew keeps installers it has already used and downloads them again if it needs them.",
            selectedByDefault: true,
            roots: [CleanerRoot("Library/Caches/Homebrew")]
        ),
        CleanerCategory(
            id: "npm-cache", title: "npm cache",
            reason: "npm downloads packages again when a project installs them.",
            selectedByDefault: true,
            roots: [CleanerRoot(".npm/_cacache")]
        ),
        CleanerCategory(
            id: "pip-cache", title: "pip cache",
            reason: "pip downloads packages again when they are installed.",
            selectedByDefault: true,
            roots: [CleanerRoot("Library/Caches/pip")]
        ),
        CleanerCategory(
            id: "yarn-cache", title: "Yarn cache",
            reason: "Yarn downloads packages again when a project installs them.",
            selectedByDefault: true,
            roots: [CleanerRoot("Library/Caches/Yarn")]
        ),
        CleanerCategory(
            id: "gradle-cache", title: "Gradle caches",
            reason: "Gradle downloads dependencies and rebuilds its caches on the next build.",
            selectedByDefault: true,
            roots: [CleanerRoot(".gradle/caches", notWhileRunning: ["com.google.android.studio", "com.jetbrains.intellij", "com.jetbrains.intellij.ce"])]
        ),
        CleanerCategory(
            id: "cocoapods-cache", title: "CocoaPods cache",
            reason: "CocoaPods downloads pods again when a project installs them.",
            selectedByDefault: true,
            roots: [CleanerRoot("Library/Caches/CocoaPods")]
        ),
        CleanerCategory(
            id: "go-build-cache", title: "Go build cache",
            reason: "Go rebuilds what it needs on the next build.",
            selectedByDefault: true,
            roots: [CleanerRoot("Library/Caches/go-build")]
        ),
        CleanerCategory(
            id: "cargo-registry-cache", title: "Cargo download cache",
            reason: "Cargo downloads crates again when a project builds.",
            selectedByDefault: true,
            roots: [CleanerRoot(".cargo/registry/cache")]
        ),
        CleanerCategory(
            id: "browser-caches", title: "Browser caches",
            reason: "Browsers download page files again as needed; history, passwords and sign-ins are kept elsewhere and are not touched.",
            selectedByDefault: true,
            roots: [
                CleanerRoot("Library/Caches/com.apple.Safari", notWhileRunning: ["com.apple.Safari"]),
                CleanerRoot("Library/Caches/Google/Chrome", notWhileRunning: ["com.google.Chrome"]),
                CleanerRoot("Library/Caches/Microsoft Edge", notWhileRunning: ["com.microsoft.edgemac"]),
                CleanerRoot("Library/Caches/BraveSoftware/Brave-Browser", notWhileRunning: ["com.brave.Browser"]),
                CleanerRoot("Library/Caches/Firefox", notWhileRunning: ["org.mozilla.firefox"]),
                CleanerRoot("Library/Caches/com.operasoftware.Opera", notWhileRunning: ["com.operasoftware.Opera"]),
                CleanerRoot("Library/Caches/Vivaldi", notWhileRunning: ["com.vivaldi.Vivaldi"]),
            ]
        ),
        CleanerCategory(
            id: "old-logs", title: "Old logs and crash reports",
            reason: "Apps write new logs as they run; these are over \(logAgeDays) days old and nothing reads them back.",
            selectedByDefault: true,
            roots: [CleanerRoot("Library/Logs")],
            selection: .filesOlderThan(days: logAgeDays, extensions: ["log", "ips", "crash", "diag", "spin", "hang", "panic"])
        ),
        CleanerCategory(
            id: "app-caches", title: "Caches of closed apps",
            reason: "Apps rebuild their caches when they next open, though they may start more slowly the first time.",
            selectedByDefault: false,
            roots: [CleanerRoot("Library/Caches")],
            selection: .appCachesNotRunning
        ),
    ]

    public static var defaultSelection: Set<String> {
        Set(builtIn.filter(\.selectedByDefault).map(\.id))
    }

    /// Places that hold a person's own data. No root may be one of them, inside one, or
    /// contain one, whatever a catalog says. Compared without regard to case.
    public static let forbiddenPaths: [String] = [
        "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public",
        ".Trash", ".ssh", ".gnupg",
        "Library/Application Support", "Library/Containers", "Library/Group Containers",
        "Library/Mail", "Library/Messages", "Library/Mobile Documents", "Library/CloudStorage",
        "Library/Keychains", "Library/Preferences", "Library/Photos", "Library/Safari",
        "Library/Developer/Xcode/Archives", "Library/Developer/CoreSimulator",
    ]

    /// Whether a root path is acceptable at all: relative, without "." or ".." parts, at least
    /// two levels deep, and clear of every forbidden place.
    public static func isPermittedRoot(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        let lower = path.lowercased()
        for forbidden in forbiddenPaths.map({ $0.lowercased() }) {
            if lower == forbidden || lower.hasPrefix(forbidden + "/") || forbidden.hasPrefix(lower + "/") { return false }
        }
        return true
    }

    /// Whether `bundleID`, or an app it is a helper or variant of, is among those running.
    public static func isRunning(_ bundleID: String, running: Set<String>) -> Bool {
        let id = bundleID.lowercased()
        return running.contains { other in
            let other = other.lowercased()
            return other == id || other.hasPrefix(id + ".") || id.hasPrefix(other + ".")
        }
    }

    /// "com.example.App": at least three dot-separated parts of letters, digits, "-" and "_".
    public static func looksLikeBundleID(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }
}

// MARK: - Scan and clean results

/// Something a scan found that can be removed. Only a scan can make one.
public struct CleanerItem: Sendable, Hashable, Identifiable {
    public var id: String { path }
    public let categoryID: String
    /// Absolute, resolved path.
    public let path: String
    /// Space on disk when scanned.
    public let bytes: UInt64
    public let modified: Date?
    /// The root it was found under, relative to the home folder.
    let rootPath: String
    /// Identity when scanned, so a replaced file is never removed in its place.
    let device: Int64
    let inode: UInt64

    init(categoryID: String, path: String, bytes: UInt64, modified: Date?, rootPath: String, device: Int64, inode: UInt64) {
        self.categoryID = categoryID
        self.path = path
        self.bytes = bytes
        self.modified = modified
        self.rootPath = rootPath
        self.device = device
        self.inode = inode
    }

    public var name: String { (path as NSString).lastPathComponent }
}

/// A place a scan left alone, and why.
public struct CleanerSkip: Sendable, Hashable {
    public enum Reason: Sendable, Hashable {
        /// macOS would not let the folder be read (privacy protection or permissions).
        case unreadable
        /// The folder is a link or sits behind one, so it is not where the catalog expects.
        case resolvesElsewhere
        /// The app it belongs to is running.
        case appRunning(String)
    }

    public let categoryID: String
    public let path: String
    public let reason: Reason
}

public struct CleanerCategoryScan: Sendable {
    public let categoryID: String
    public let items: [CleanerItem]
    public var bytes: UInt64 { items.reduce(0) { $0 + $1.bytes } }
}

public struct CleanerScan: Sendable {
    public let date: Date
    /// One entry per scanned category, in catalog order.
    public let categories: [CleanerCategoryScan]
    public let skipped: [CleanerSkip]
    public var items: [CleanerItem] { categories.flatMap(\.items) }
    public var totalBytes: UInt64 { categories.reduce(0) { $0 + $1.bytes } }
}

public enum CleanMode: String, Sendable, Codable {
    /// Moved to the Trash, so it can be put back. Space is freed when the Trash is emptied.
    case trash
    /// Deleted at once.
    case delete
}

public struct CleanOutcome: Sendable {
    public let item: CleanerItem
    /// Nil when it was removed; otherwise why it was not.
    public let failure: String?
    public var succeeded: Bool { failure == nil }
}

public struct CleanReport: Sendable {
    public let mode: CleanMode
    public let outcomes: [CleanOutcome]
    /// Space on disk (as scanned) of what was removed or moved to the Trash.
    public var freedBytes: UInt64 { outcomes.filter(\.succeeded).reduce(0) { $0 + $1.item.bytes } }
    public var failures: [CleanOutcome] { outcomes.filter { !$0.succeeded } }
}

// MARK: - Cleaner

/// Scans for and removes what the catalog allows. A value type with no shared state: scanning
/// and cleaning are safe on any thread, though one clean at a time makes the most sense.
public struct Cleaner: Sendable {
    public let home: URL
    public let catalog: [CleanerCategory]
    private let moveToTrash: @Sendable (URL) throws -> Void

    /// How deep `filesOlderThan` looks under its root.
    static let maximumFileDepth = 6

    public init(home: URL) {
        self.init(home: home, catalog: CleanerCatalog.builtIn, moveToTrash: { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        })
    }

    /// For tests: another catalog, and a stand-in for the Trash.
    init(home: URL, catalog: [CleanerCategory], moveToTrash: @escaping @Sendable (URL) throws -> Void) {
        self.home = home
        self.catalog = catalog
        self.moveToTrash = moveToTrash
    }

    public func category(_ id: String) -> CleanerCategory? { catalog.first { $0.id == id } }

    // MARK: Scan

    /// Lists what the chosen categories would remove, changing nothing.
    public func scan(categoryIDs: Set<String>, running: Set<String>, now: Date = Date()) -> CleanerScan {
        var results: [CleanerCategoryScan] = []
        var skipped: [CleanerSkip] = []
        guard let homeReal = resolvedHome() else { return CleanerScan(date: now, categories: [], skipped: []) }

        for category in catalog where categoryIDs.contains(category.id) {
            var items: [CleanerItem] = []
            for root in category.roots {
                guard CleanerCatalog.isPermittedRoot(root.path) else { continue }
                let literal = homeReal + "/" + root.path
                var info = stat()
                guard lstat(literal, &info) == 0 else { continue }   // not there: nothing to do
                guard let rootReal = resolvedRoot(root, homeReal: homeReal) else {
                    skipped.append(CleanerSkip(categoryID: category.id, path: literal, reason: .resolvesElsewhere))
                    continue
                }
                if let app = root.notWhileRunning.first(where: { CleanerCatalog.isRunning($0, running: running) }) {
                    skipped.append(CleanerSkip(categoryID: category.id, path: rootReal, reason: .appRunning(app)))
                    continue
                }
                let found = candidates(in: rootReal, root: root, category: category, running: running, now: now)
                guard let found else {
                    skipped.append(CleanerSkip(categoryID: category.id, path: rootReal, reason: .unreadable))
                    continue
                }
                skipped.append(contentsOf: found.skipped)
                items.append(contentsOf: found.items)
            }
            results.append(CleanerCategoryScan(categoryID: category.id, items: items.sorted { $0.bytes > $1.bytes }))
        }
        return CleanerScan(date: now, categories: results, skipped: skipped)
    }

    private func candidates(in rootReal: String, root: CleanerRoot, category: CleanerCategory, running: Set<String>, now: Date)
        -> (items: [CleanerItem], skipped: [CleanerSkip])? {
        var paths: [String] = []
        var skipped: [CleanerSkip] = []
        switch category.selection {
        case .everything, .appCachesNotRunning:
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: rootReal) else { return nil }
            for name in names.sorted() {
                if case .appCachesNotRunning = category.selection,
                   CleanerCatalog.looksLikeBundleID(name), CleanerCatalog.isRunning(name, running: running),
                   accepts(name: name, root: root, category: category, running: []) {
                    skipped.append(CleanerSkip(categoryID: category.id, path: rootReal + "/" + name, reason: .appRunning(name)))
                    continue
                }
                guard accepts(name: name, root: root, category: category, running: running) else { continue }
                paths.append(rootReal + "/" + name)
            }
        case .filesOlderThan:
            paths = filesUnder(rootReal)
        }

        let items = paths.compactMap { path -> CleanerItem? in
            var info = stat()
            guard lstat(path, &info) == 0, !isLink(info) else { return nil }   // links take no space and are never items
            guard acceptsFile(info, path: path, category: category, now: now) else { return nil }
            return CleanerItem(
                categoryID: category.id, path: path, bytes: Self.sizeOnDisk(path),
                modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)),
                rootPath: root.path, device: Int64(info.st_dev), inode: UInt64(info.st_ino)
            )
        }
        return (items, skipped)
    }

    /// Regular files below `root`, not following links, not crossing into other volumes.
    private func filesUnder(_ root: String) -> [String] {
        var result: [String] = []
        Self.walk(root) { path, info, level in
            if (info.st_mode & S_IFMT) == S_IFREG, level >= 1 { result.append(path) }
            return level < Self.maximumFileDepth
        }
        return result
    }

    // MARK: Clean

    /// Removes scanned items. Every item is checked again just before removal: it must still be
    /// the same file, strictly inside a permitted root of its category, and not in use. Anything
    /// that fails a check is left alone and reported with the reason.
    public func clean(_ items: [CleanerItem], mode: CleanMode, running: Set<String>, now: Date = Date()) -> CleanReport {
        var outcomes: [CleanOutcome] = []
        for item in items {
            if let problem = refusal(for: item, running: running, now: now) {
                outcomes.append(CleanOutcome(item: item, failure: problem))
                continue
            }
            do {
                let url = URL(fileURLWithPath: item.path, isDirectory: false)
                switch mode {
                case .trash: try moveToTrash(url)
                case .delete: try FileManager.default.removeItem(at: url)
                }
                outcomes.append(CleanOutcome(item: item, failure: nil))
            } catch {
                outcomes.append(CleanOutcome(item: item, failure: error.localizedDescription))
            }
        }
        return CleanReport(mode: mode, outcomes: outcomes)
    }

    /// Why an item must not be removed right now, or nil when it may.
    func refusal(for item: CleanerItem, running: Set<String>, now: Date) -> String? {
        guard let homeReal = resolvedHome() else { return "The home folder is missing or unusable." }
        guard let category = category(item.categoryID) else { return "Unknown category." }
        guard let root = category.roots.first(where: { $0.path == item.rootPath }), CleanerCatalog.isPermittedRoot(root.path) else {
            return "Not one of this category's folders."
        }
        guard let rootReal = resolvedRoot(root, homeReal: homeReal) else { return "Its folder is not where it should be." }
        if let app = root.notWhileRunning.first(where: { CleanerCatalog.isRunning($0, running: running) }) {
            return "\(app) is running."
        }

        // The item as it is now, resolved through its parent but never through itself.
        let parent = (item.path as NSString).deletingLastPathComponent
        let name = (item.path as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", let parentReal = Self.realPath(parent) else { return "It is no longer there." }
        let current = parentReal + "/" + name
        guard current == item.path else { return "Its path now leads somewhere else." }
        guard current.hasPrefix(rootReal + "/"), current != rootReal, current != homeReal, current != "/" else {
            return "It is not inside its category's folder."
        }
        let relative = current.dropFirst(rootReal.count + 1)
        switch category.selection {
        case .everything, .appCachesNotRunning:
            guard !relative.contains("/") else { return "It is not directly inside its category's folder." }
            guard accepts(name: String(relative), root: root, category: category, running: running) else {
                return "It is in use or no longer covered by its category."
            }
        case .filesOlderThan:
            guard relative.split(separator: "/").count <= Self.maximumFileDepth else { return "It is too deep inside its folder." }
        }

        var info = stat()
        guard lstat(current, &info) == 0 else { return "It is no longer there." }
        guard !isLink(info) else { return "It has been replaced by a link." }
        guard Int64(info.st_dev) == item.device, UInt64(info.st_ino) == item.inode else { return "It has been replaced since the scan." }
        guard acceptsFile(info, path: current, category: category, now: now) else { return "It is no longer covered by its category." }
        return nil
    }

    // MARK: Rules shared by scan and clean

    /// Whether an entry directly inside a root belongs to the category.
    private func accepts(name: String, root: CleanerRoot, category: CleanerCategory, running: Set<String>) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return false }
        switch category.selection {
        case .everything:
            return true
        case .filesOlderThan:
            return false
        case .appCachesNotRunning:
            guard CleanerCatalog.looksLikeBundleID(name), !name.lowercased().hasPrefix("com.apple."),
                  !CleanerCatalog.isRunning(name, running: running) else { return false }
            // Leave folders another category covers to that category (and its own rules).
            let claimed = catalog.flatMap(\.roots).map(\.path).filter { $0 != root.path }
            let mine = (root.path + "/" + name).lowercased()
            return !claimed.contains { other in
                let other = other.lowercased()
                return other == mine || other.hasPrefix(mine + "/")
            }
        }
    }

    /// The per-file part of the rule (age, kind), checked on the item's own `lstat`.
    private func acceptsFile(_ info: stat, path: String, category: CleanerCategory, now: Date) -> Bool {
        switch category.selection {
        case .everything, .appCachesNotRunning:
            let kind = info.st_mode & S_IFMT
            return kind == S_IFDIR || kind == S_IFREG
        case let .filesOlderThan(days, extensions):
            guard (info.st_mode & S_IFMT) == S_IFREG, days > 0 else { return false }
            let name = (path as NSString).lastPathComponent.lowercased()
            let ext = (name as NSString).pathExtension
            guard extensions.contains(ext) || name.contains(".log.") else { return false }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            return now.timeIntervalSince(modified) > TimeInterval(days) * 86_400
        }
    }

    // MARK: Paths

    /// The home folder's real path, or nil if it is empty, missing, not a folder, or "/".
    private func resolvedHome() -> String? {
        let path = home.path
        guard home.isFileURL, path.hasPrefix("/"), let real = Self.realPath(path), real != "/" else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        return real
    }

    /// The root's real path, only if it is a real folder exactly where the catalog says: any link
    /// along the way, or a root that is itself a link, gives nil.
    private func resolvedRoot(_ root: CleanerRoot, homeReal: String) -> String? {
        guard CleanerCatalog.isPermittedRoot(root.path) else { return nil }
        let literal = homeReal + "/" + root.path
        var info = stat()
        guard lstat(literal, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, let real = Self.realPath(literal) else { return nil }
        // realpath may correct letter case on a case-insensitive disk; anything else is a redirect.
        guard real.lowercased() == literal.lowercased(), real.hasPrefix(homeReal + "/") else { return nil }
        return real
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func isLink(_ info: stat) -> Bool { (info.st_mode & S_IFMT) == S_IFLNK }

    // MARK: Sizes

    /// Space on disk of a file or folder, counting each hard-linked file once and never
    /// following links or crossing into another volume. Unreadable parts count as nothing.
    public static func sizeOnDisk(_ path: String) -> UInt64 {
        var total: UInt64 = 0
        var seen = Set<UInt64>()
        walk(path) { _, info, _ in
            if (info.st_mode & S_IFMT) != S_IFDIR, info.st_nlink > 1 {
                guard seen.insert(UInt64(info.st_ino)).inserted else { return true }
            }
            total += UInt64(max(0, info.st_blocks)) * 512
            return true
        }
        return total
    }

    /// Visits `path` and everything under it with `fts`, physically (links are reported, not
    /// followed) and on one volume. `visit` returns false to skip a folder's contents.
    static func walk(_ path: String, _ visit: (String, stat, Int) -> Bool) {
        guard let start = strdup(path) else { return }
        defer { free(start) }
        var paths: [UnsafeMutablePointer<CChar>?] = [start, nil]
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
        defer { fts_close(fts) }
        while let entry = fts_read(fts) {
            let info = Int32(entry.pointee.fts_info)
            switch info {
            case FTS_D, FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT:
                guard let statp = entry.pointee.fts_statp else { continue }
                let entryPath = String(cString: entry.pointee.fts_path)
                let descend = visit(entryPath, statp.pointee, Int(entry.pointee.fts_level))
                if info == FTS_D, !descend { fts_set(fts, entry, FTS_SKIP) }
            default:
                continue   // FTS_DP (leaving a folder), FTS_DNR (unreadable), FTS_ERR, FTS_NS
            }
        }
    }
}
