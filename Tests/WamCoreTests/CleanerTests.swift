import Foundation
import Testing
@testable import WamCore

// Every test here works inside its own temporary folder with a made-up home laid out in it.
// Nothing outside that folder is read for cleaning, and nothing outside it is ever removed:
// "moving to the Trash" goes to a stand-in Trash folder inside the sandbox too.

private let day: TimeInterval = 86_400

private final class Sandbox {
    let base: URL
    let home: URL
    /// A folder next to the home, standing for everything the cleaner must never touch.
    let outside: URL
    let trash: URL

    init() throws {
        let fm = FileManager.default
        let raw = fm.temporaryDirectory.appendingPathComponent("WamCleanerTests-\(UUID().uuidString)")
        try fm.createDirectory(at: raw, withIntermediateDirectories: true)
        // Work with the resolved path (/var is a link to /private/var), as the cleaner does.
        base = URL(fileURLWithPath: Cleaner.realPath(raw.path)!)
        home = base.appendingPathComponent("home")
        outside = base.appendingPathComponent("outside")
        trash = base.appendingPathComponent("trash")
        for folder in [home, outside, trash] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    }

    deinit {
        // Undo any permission changes before removing the sandbox.
        if let paths = FileManager.default.enumerator(atPath: base.path) {
            for case let path as String in paths {
                chmod(base.appendingPathComponent(path).path, 0o755)
            }
        }
        try? FileManager.default.removeItem(at: base)
    }

    @discardableResult
    func file(_ relative: String, in folder: URL? = nil, bytes: Int = 8192, ageDays: Double = 0) throws -> URL {
        let url = (folder ?? home).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
        if ageDays > 0 {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ageDays * day)], ofItemAtPath: url.path)
        }
        return url
    }

    func folder(_ relative: String, in parent: URL? = nil) throws -> URL {
        let url = (parent ?? home).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func link(_ relative: String, to target: URL) throws {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
    }

    func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    func cleaner(home: URL? = nil, catalog: [CleanerCategory] = CleanerCatalog.builtIn) -> Cleaner {
        let trash = self.trash
        return Cleaner(home: home ?? self.home, catalog: catalog, moveToTrash: { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
        })
    }
}

private func forged(_ category: String, path: String, root: String, like item: CleanerItem? = nil) -> CleanerItem {
    CleanerItem(categoryID: category, path: path, bytes: 1, modified: nil, rootPath: root, device: item?.device ?? 0, inode: item?.inode ?? 0)
}

private func identity(_ path: String) -> (device: Int64, inode: UInt64) {
    var info = stat()
    _ = lstat(path, &info)
    return (Int64(info.st_dev), UInt64(info.st_ino))
}

// MARK: - Catalog

@Suite struct CleanerCatalogTests {
    @Test func everyBuiltInRootIsPermitted() {
        for category in CleanerCatalog.builtIn {
            #expect(!category.roots.isEmpty, "\(category.id)")
            for root in category.roots {
                #expect(CleanerCatalog.isPermittedRoot(root.path), "\(category.id): \(root.path)")
            }
        }
    }

    @Test func idsAreUniqueAndEveryCategoryExplainsItself() {
        let ids = CleanerCatalog.builtIn.map(\.id)
        #expect(Set(ids).count == ids.count)
        for category in CleanerCatalog.builtIn {
            #expect(!category.title.isEmpty)
            #expect(category.reason.hasSuffix("."))
            #expect(category.reason.filter { $0 == "." }.count == 1, "\(category.id): one sentence")
        }
    }

    @Test func broaderCategoriesAreOffByDefault() {
        #expect(!CleanerCatalog.defaultSelection.contains("app-caches"))
        #expect(!CleanerCatalog.defaultSelection.contains("xcode-device-support"))
        #expect(CleanerCatalog.defaultSelection.contains("xcode-derived-data"))
    }

    @Test func catalogIsGeneric() {
        for root in CleanerCatalog.builtIn.flatMap(\.roots) {
            #expect(!root.path.hasPrefix("/"))
            #expect(!root.path.contains("Users"))
        }
    }

    @Test func forbiddenAndMalformedRootsAreRejected() {
        let rejected = [
            "", "/", "Library", "Library/", "/Library/Caches/pip", "Library/Caches/",
            "Documents/cache", "Downloads/x", "Desktop/x", "Pictures/x", "Movies/x", "Music/x",
            ".Trash/x", "library/mail/V10", "Library/Mail/x", "Library/Application Support/App/Cache",
            "Library/Containers/com.example.app/Data/Library/Caches", "Library/Group Containers/x",
            "Library/Mobile Documents/x", "Library/Application Support/MobileSync/Backup",
            "Library/Caches/../Documents", "Library/./Caches", "Library//Caches",
            "Library/Developer/Xcode", "Library/Developer/Xcode/Archives/2026",
            "Library/Developer/CoreSimulator/Devices",
        ]
        for path in rejected {
            #expect(!CleanerCatalog.isPermittedRoot(path), "\(path)")
        }
        #expect(CleanerCatalog.isPermittedRoot("Library/Caches/pip"))
    }

    @Test func runningMatchesHelpersAndVariants() {
        let running: Set<String> = ["com.example.Editor", "org.example.browser.helper"]
        #expect(CleanerCatalog.isRunning("com.example.editor", running: running))
        #expect(CleanerCatalog.isRunning("com.example.Editor.ShipIt", running: running))
        #expect(CleanerCatalog.isRunning("org.example.browser", running: running))
        #expect(!CleanerCatalog.isRunning("com.example.EditorPro", running: running))
        #expect(!CleanerCatalog.isRunning("com.other.app", running: running))
    }

    @Test func bundleIDShape() {
        #expect(CleanerCatalog.looksLikeBundleID("com.example.App"))
        #expect(CleanerCatalog.looksLikeBundleID("org.example.my-app_2"))
        #expect(!CleanerCatalog.looksLikeBundleID("Homebrew"))
        #expect(!CleanerCatalog.looksLikeBundleID("example.app"))
        #expect(!CleanerCatalog.looksLikeBundleID("com..app"))
        #expect(!CleanerCatalog.looksLikeBundleID("com.example.My App"))
    }
}

// MARK: - Scan

@Suite struct CleanerScanTests {
    @Test func scanListsItemsWithSizesAndChangesNothing() throws {
        let box = try Sandbox()
        let a = try box.file("Library/Caches/pip/http/a.bin", bytes: 100_000)
        let b = try box.file("Library/Caches/pip/wheels/b.bin", bytes: 50_000)
        try box.file("Library/Developer/Xcode/DerivedData/Project-abc/Build/x.o", bytes: 30_000)

        let scan = box.cleaner().scan(categoryIDs: ["pip-cache", "xcode-derived-data", "npm-cache"], running: [])
        let pip = try #require(scan.categories.first { $0.categoryID == "pip-cache" })
        #expect(pip.items.map(\.name).sorted() == ["http", "wheels"])
        #expect(pip.bytes >= 150_000)
        #expect(scan.categories.first { $0.categoryID == "xcode-derived-data" }?.items.map(\.name) == ["Project-abc"])
        #expect(scan.categories.first { $0.categoryID == "npm-cache" }?.items.isEmpty == true)
        #expect(scan.totalBytes == scan.items.reduce(0) { $0 + $1.bytes })
        #expect(scan.skipped.isEmpty)
        #expect(box.exists(a) && box.exists(b))
    }

    @Test func onlyChosenCategoriesAreScanned() throws {
        let box = try Sandbox()
        try box.file("Library/Caches/pip/a.bin")
        try box.file("Library/Caches/Yarn/b.bin")
        let scan = box.cleaner().scan(categoryIDs: ["yarn-cache"], running: [])
        #expect(scan.categories.map(\.categoryID) == ["yarn-cache"])
        #expect(scan.items.map(\.name) == ["b.bin"])
    }

    @Test func hardLinkedFilesCountOnce() throws {
        let box = try Sandbox()
        let original = try box.file("Library/Caches/pip/one/data.bin", bytes: 200_000)
        try FileManager.default.linkItem(at: original, to: box.home.appendingPathComponent("Library/Caches/pip/one/again.bin"))
        let size = Cleaner.sizeOnDisk(box.home.appendingPathComponent("Library/Caches/pip/one").path)
        #expect(size >= 200_000)
        #expect(size < 400_000)
    }

    @Test func unreadableRootIsSkippedNotAnError() throws {
        let box = try Sandbox()
        try box.file("Library/Caches/pip/a.bin")
        let root = box.home.appendingPathComponent("Library/Caches/pip")
        chmod(root.path, 0o000)
        defer { chmod(root.path, 0o755) }
        let scan = box.cleaner().scan(categoryIDs: ["pip-cache"], running: [])
        #expect(scan.items.isEmpty)
        #expect(scan.skipped.map(\.reason) == [.unreadable])
    }

    @Test func oldLogsOnlyOldFilesWithLogExtensions() throws {
        let box = try Sandbox()
        try box.file("Library/Logs/App/old.log", ageDays: 45)
        try box.file("Library/Logs/App/old.log.1", ageDays: 45)
        try box.file("Library/Logs/DiagnosticReports/Thing-2026.ips", ageDays: 90)
        try box.file("Library/Logs/App/new.log", ageDays: 2)
        try box.file("Library/Logs/App/settings.plist", ageDays: 400)
        try box.file("Library/Logs/App/notes.txt", ageDays: 400)
        let oldFolder = try box.folder("Library/Logs/Empty")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-400 * day)], ofItemAtPath: oldFolder.path)

        let scan = box.cleaner().scan(categoryIDs: ["old-logs"], running: [])
        #expect(Set(scan.items.map(\.name)) == ["old.log", "old.log.1", "Thing-2026.ips"])
    }
}

// MARK: - Clean

@Suite struct CleanerCleanTests {
    @Test func deleteRemovesOnlyScannedItemsAndKeepsTheRoot() throws {
        let box = try Sandbox()
        try box.file("Library/Caches/pip/http/a.bin")
        try box.file("Library/Caches/pip/b.bin")
        let keep = try box.file("Library/Caches/pipx/keep.bin")
        let mine = try box.file("Documents/mine.txt")
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["pip-cache"], running: [])
        let report = cleaner.clean(scan.items, mode: .delete, running: [])

        #expect(report.failures.isEmpty)
        #expect(report.freedBytes == scan.totalBytes)
        let root = box.home.appendingPathComponent("Library/Caches/pip")
        #expect(box.exists(root))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(box.exists(keep) && box.exists(mine))
    }

    @Test func trashModeMovesItemsToTheTrash() throws {
        let box = try Sandbox()
        try box.file("Library/Caches/Homebrew/downloads/pkg.tar.gz", bytes: 20_000)
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["homebrew-cache"], running: [])
        let report = cleaner.clean(scan.items, mode: .trash, running: [])
        #expect(report.mode == .trash)
        #expect(report.failures.isEmpty)
        #expect(!box.exists(box.home.appendingPathComponent("Library/Caches/Homebrew/downloads")))
        let trashed = try FileManager.default.contentsOfDirectory(atPath: box.trash.path)
        #expect(trashed.count == 1 && trashed[0].hasSuffix("-downloads"))
    }

    // Invariant: every removed path lies strictly inside one of its category's roots.
    @Test func forgedPathsOutsideARootAreRefused() throws {
        let box = try Sandbox()
        let root = try box.folder("Library/Caches/pip")
        try box.file("Library/Caches/pip/a.bin")
        let mine = try box.file("Documents/mine.txt")
        let elsewhere = try box.file("x.bin", in: box.outside)
        let cleaner = box.cleaner()

        let attempts = [
            forged("pip-cache", path: mine.path, root: "Library/Caches/pip", like: nil),
            forged("pip-cache", path: elsewhere.path, root: "Library/Caches/pip"),
            forged("pip-cache", path: root.path, root: "Library/Caches/pip"),                          // the root itself
            forged("pip-cache", path: box.home.path, root: "Library/Caches/pip"),                      // the home folder
            forged("pip-cache", path: "/", root: "Library/Caches/pip"),
            forged("pip-cache", path: root.path + "/../../../Documents/mine.txt", root: "Library/Caches/pip"),
            forged("pip-cache", path: mine.path, root: "Documents"),                                   // a root not in the catalog
            forged("no-such-category", path: root.path + "/a.bin", root: "Library/Caches/pip"),
            forged("yarn-cache", path: root.path + "/a.bin", root: "Library/Caches/pip"),               // another category's root
        ]
        let report = cleaner.clean(attempts, mode: .delete, running: [])
        #expect(report.outcomes.allSatisfy { !$0.succeeded })
        #expect(box.exists(mine) && box.exists(elsewhere) && box.exists(root))
        #expect(box.exists(root.appendingPathComponent("a.bin")))
    }

    // Invariant: clean accepts only items a scan produced. Even with a path inside a root, an
    // item whose identity does not match what is on disk is refused.
    @Test func itemsNotFromAScanAreRefused() throws {
        let box = try Sandbox()
        let target = try box.file("Library/Caches/pip/a.bin")
        let fake = forged("pip-cache", path: target.path, root: "Library/Caches/pip")
        let report = box.cleaner().clean([fake], mode: .delete, running: [])
        #expect(report.failures.count == 1)
        #expect(box.exists(target))
    }

    @Test func aRootThatIsALinkRemovesNothing() throws {
        let box = try Sandbox()
        let precious = try box.file("precious/data.bin", in: box.outside)
        try box.link("Library/Caches/pip", to: precious.deletingLastPathComponent())
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["pip-cache"], running: [])
        #expect(scan.items.isEmpty)
        #expect(scan.skipped.map(\.reason) == [.resolvesElsewhere])

        let id = identity(precious.path)
        let item = CleanerItem(categoryID: "pip-cache", path: box.home.path + "/Library/Caches/pip/data.bin", bytes: 1, modified: nil,
                               rootPath: "Library/Caches/pip", device: id.device, inode: id.inode)
        #expect(cleaner.clean([item], mode: .delete, running: []).failures.count == 1)
        #expect(box.exists(precious))
    }

    @Test func aLinkFurtherUpTheRootRemovesNothing() throws {
        let box = try Sandbox()
        let precious = try box.file("Stuff/pip/data.bin", in: box.outside)
        try box.link("Library/Caches", to: box.outside.appendingPathComponent("Stuff"))
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["pip-cache"], running: [])
        #expect(scan.items.isEmpty)
        #expect(scan.skipped.map(\.reason) == [.resolvesElsewhere])

        let id = identity(precious.path)
        let item = CleanerItem(categoryID: "pip-cache", path: precious.path, bytes: 1, modified: nil,
                               rootPath: "Library/Caches/pip", device: id.device, inode: id.inode)
        #expect(cleaner.clean([item], mode: .delete, running: []).failures.count == 1)
        #expect(box.exists(precious))
    }

    // Invariant: links are never followed. A link inside a root is not an item, and removing a
    // folder that contains a link removes the link, never what it points to.
    @Test func linksAreNeverFollowed() throws {
        let box = try Sandbox()
        let precious = try box.file("precious/data.bin", in: box.outside, bytes: 500_000)
        try box.file("Library/Caches/pip/real/a.bin", bytes: 4096)
        try box.link("Library/Caches/pip/shortcut", to: precious.deletingLastPathComponent())
        try box.link("Library/Caches/pip/real/inner", to: precious.deletingLastPathComponent())
        try box.link("Library/Caches/pip/file-link", to: precious)

        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["pip-cache"], running: [])
        #expect(scan.items.map(\.name) == ["real"])
        #expect(scan.totalBytes < 500_000, "the link's target is not counted")

        #expect(cleaner.clean(scan.items, mode: .delete, running: []).failures.isEmpty)
        #expect(box.exists(precious))
        #expect(try Data(contentsOf: precious).count == 500_000)
        #expect(box.exists(box.home.appendingPathComponent("Library/Caches/pip/shortcut")))
    }

    // Invariant: items are re-checked at the moment of removal.
    @Test func itemReplacedByALinkAfterTheScanIsRefused() throws {
        let box = try Sandbox()
        let precious = try box.file("precious/data.bin", in: box.outside)
        let cached = try box.folder("Library/Caches/pip/http")
        try box.file("a.bin", in: cached)
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["pip-cache"], running: [])
        #expect(scan.items.count == 1)

        try FileManager.default.removeItem(at: cached)
        try FileManager.default.createSymbolicLink(at: cached, withDestinationURL: precious.deletingLastPathComponent())

        for mode in [CleanMode.delete, .trash] {
            let report = cleaner.clean(scan.items, mode: mode, running: [])
            #expect(report.failures.count == 1)
        }
        #expect(box.exists(precious))
        #expect(box.exists(cached))
    }

    @Test func itemReplacedByAnotherFileAfterTheScanIsRefused() throws {
        let box = try Sandbox()
        let item = try box.file("Library/Caches/pip/a.bin")
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["pip-cache"], running: [])
        try FileManager.default.removeItem(at: item)
        try box.file("Library/Caches/pip/a.bin", bytes: 100)
        #expect(cleaner.clean(scan.items, mode: .delete, running: []).failures.count == 1)
        #expect(box.exists(item))
    }

    @Test func parentSwappedForALinkAfterTheScanIsRefused() throws {
        let box = try Sandbox()
        try box.file("Library/Logs/App/old.log", ageDays: 60)
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["old-logs"], running: [])
        #expect(scan.items.count == 1)

        // Move the real folder (same inode for the file) out of the root and link it back.
        let moved = box.outside.appendingPathComponent("App")
        try FileManager.default.moveItem(at: box.home.appendingPathComponent("Library/Logs/App"), to: moved)
        try box.link("Library/Logs/App", to: moved)

        #expect(cleaner.clean(scan.items, mode: .delete, running: []).failures.count == 1)
        #expect(box.exists(moved.appendingPathComponent("old.log")))
    }

    @Test func logTouchedAfterTheScanIsRefused() throws {
        let box = try Sandbox()
        let log = try box.file("Library/Logs/App/old.log", ageDays: 60)
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["old-logs"], running: [])
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: log.path)
        #expect(cleaner.clean(scan.items, mode: .delete, running: []).failures.count == 1)
        #expect(box.exists(log))
    }

    // Invariant: caches of running apps and browsers are left alone.
    @Test func runningBrowserCacheIsLeftAlone() throws {
        let box = try Sandbox()
        let cache = try box.file("Library/Caches/Google/Chrome/Default/Cache/data", bytes: 10_000)
        let cleaner = box.cleaner()

        let whileRunning = cleaner.scan(categoryIDs: ["browser-caches"], running: ["com.google.Chrome"])
        #expect(whileRunning.items.isEmpty)
        #expect(whileRunning.skipped.map(\.reason) == [.appRunning("com.google.Chrome")])

        // Scanned while closed, then opened before the clean.
        let scan = cleaner.scan(categoryIDs: ["browser-caches"], running: [])
        #expect(scan.items.map(\.name) == ["Default"])
        let report = cleaner.clean(scan.items, mode: .delete, running: ["com.google.Chrome.helper"])
        #expect(report.failures.count == 1)
        #expect(box.exists(cache))

        #expect(cleaner.clean(scan.items, mode: .delete, running: []).failures.isEmpty)
        #expect(!box.exists(cache))
    }

    @Test func appCachesSkipRunningAppleAndClaimedFolders() throws {
        let box = try Sandbox()
        try box.file("Library/Caches/com.example.Closed/a.bin")
        try box.file("Library/Caches/com.example.Open/a.bin")
        try box.file("Library/Caches/com.example.Open.ShipIt/a.bin")
        try box.file("Library/Caches/com.apple.Something/a.bin")
        try box.file("Library/Caches/com.apple.Safari/a.bin")
        try box.file("Library/Caches/org.swift.swiftpm/repositories/a.bin")
        try box.file("Library/Caches/com.operasoftware.Opera/a.bin")
        try box.file("Library/Caches/Homebrew/a.bin")
        try box.file("Library/Caches/loose-file.db")
        let cleaner = box.cleaner()

        let scan = cleaner.scan(categoryIDs: ["app-caches"], running: ["com.example.Open"])
        #expect(scan.items.map(\.name) == ["com.example.Closed"])
        #expect(Set(scan.skipped.map(\.path).map { ($0 as NSString).lastPathComponent }) == ["com.example.Open", "com.example.Open.ShipIt"])

        let report = cleaner.clean(scan.items, mode: .delete, running: ["com.example.Closed"])
        #expect(report.failures.count == 1, "opened between scan and clean")
        #expect(box.exists(box.home.appendingPathComponent("Library/Caches/com.example.Closed")))
    }

    // Invariant: an empty or missing home, or a home of "/", removes nothing.
    @Test func emptyMissingOrRootHomeRemovesNothing() throws {
        let box = try Sandbox()
        let target = try box.file("Library/Caches/pip/a.bin")
        let scan = box.cleaner().scan(categoryIDs: ["pip-cache"], running: [])
        #expect(scan.items.count == 1)

        let homes = [
            URL(string: "about:blank")!,
            URL(fileURLWithPath: "/"),
            box.base.appendingPathComponent("no-such-home"),
            box.outside,                                         // a different, valid home
            box.home.appendingPathComponent("Library/Caches/pip/a.bin"),   // not a folder
        ]
        for home in homes {
            let cleaner = box.cleaner(home: home)
            #expect(cleaner.scan(categoryIDs: Set(CleanerCatalog.builtIn.map(\.id)), running: []).items.isEmpty, "\(home.path)")
            #expect(cleaner.clean(scan.items, mode: .delete, running: []).failures.count == 1, "\(home.path)")
        }
        #expect(box.exists(target))
    }

    // A catalog can only be swapped in by tests, but even a bad one cannot reach forbidden places.
    @Test func forbiddenRootInACatalogRemovesNothing() throws {
        let box = try Sandbox()
        let mine = try box.file("Documents/Notes/mine.txt")
        let bad = [CleanerCategory(id: "bad", title: "Bad", reason: "Not safe.", selectedByDefault: true, roots: [CleanerRoot("Documents/Notes")])]
        let cleaner = box.cleaner(catalog: bad)
        #expect(cleaner.scan(categoryIDs: ["bad"], running: []).items.isEmpty)

        let id = identity(mine.path)
        let item = CleanerItem(categoryID: "bad", path: mine.path, bytes: 1, modified: nil, rootPath: "Documents/Notes", device: id.device, inode: id.inode)
        #expect(cleaner.clean([item], mode: .delete, running: []).failures.count == 1)
        #expect(box.exists(mine))
    }

    @Test func cleaningTwiceReportsTheSecondAsFailed() throws {
        let box = try Sandbox()
        try box.file("Library/Caches/pip/a.bin")
        let cleaner = box.cleaner()
        let scan = cleaner.scan(categoryIDs: ["pip-cache"], running: [])
        #expect(cleaner.clean(scan.items, mode: .delete, running: []).failures.isEmpty)
        let again = cleaner.clean(scan.items, mode: .delete, running: [])
        #expect(again.failures.count == 1)
        #expect(again.freedBytes == 0)
    }
}
