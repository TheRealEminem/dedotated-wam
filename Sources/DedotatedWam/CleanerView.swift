import AppKit
import SwiftUI
import WamCore

/// Sizes and speeds on disk, counted in thousands the way Finder does (a "245 GB" disk reads 245 GB).
enum DiskFormat {
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()

    static func size(_ bytes: UInt64) -> String {
        formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 1 { return "0" }
        return size(UInt64(bytesPerSecond.rounded())) + "/s"
    }
}

/// Runs the cleaner off the main thread and holds what the Storage tab shows of it.
/// Lives as long as the details window, so a scan is not thrown away by switching tabs.
final class CleanerModel: ObservableObject {
    enum Phase {
        case idle
        case scanning
        case scanned(CleanerScan)
        case cleaning
        case done(CleanReport)
    }

    @Published private(set) var phase = Phase.idle
    /// Category ids ticked for cleaning.
    @Published var selected = CleanerCatalog.defaultSelection
    @Published var mode = CleanMode.trash
    /// True once Clean has been pressed and is waiting for the second, confirming press.
    @Published var confirming = false

    let cleaner: Cleaner
    private let runningApps: () -> Set<String>

    /// - Parameters:
    ///   - home: the folder to clean in. Anything but the real home folder is for previews.
    ///   - runningApps: bundle ids to leave alone, asked for at the moment of each scan and clean.
    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        runningApps: @escaping () -> Set<String> = {
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        }
    ) {
        cleaner = Cleaner(home: home)
        self.runningApps = runningApps
    }

    var categories: [CleanerCategory] { cleaner.catalog }

    /// What is ticked, out of the last scan.
    var chosenItems: [CleanerItem] {
        guard case .scanned(let scan) = phase else { return [] }
        return scan.categories.filter { selected.contains($0.categoryID) }.flatMap(\.items)
    }

    var chosenBytes: UInt64 { chosenItems.reduce(0) { $0 + $1.bytes } }

    /// Looks at every category, ticked or not, so each can show its size. Changes nothing on disk.
    func scan() {
        guard !isBusy else { return }
        phase = .scanning
        confirming = false
        let running = runningApps()
        let ids = Set(categories.map(\.id))
        DispatchQueue.global(qos: .userInitiated).async { [cleaner] in
            let scan = cleaner.scan(categoryIDs: ids, running: running)
            DispatchQueue.main.async { self.phase = .scanned(scan) }
        }
    }

    /// Removes what is ticked. The cleaner checks every item again before touching it.
    func clean() {
        let items = chosenItems
        guard !items.isEmpty, !isBusy else { return }
        phase = .cleaning
        confirming = false
        let running = runningApps()
        let mode = mode
        DispatchQueue.global(qos: .userInitiated).async { [cleaner] in
            let report = cleaner.clean(items, mode: mode, running: running)
            DispatchQueue.main.async { self.phase = .done(report) }
        }
    }

    private var isBusy: Bool {
        switch phase {
        case .scanning, .cleaning: return true
        default: return false
        }
    }

    /// Preview rendering only: a finished scan without the wait.
    func scanNow() {
        phase = .scanned(cleaner.scan(categoryIDs: Set(categories.map(\.id)), running: runningApps()))
    }
}

/// The "free up space" card on the Storage tab.
struct CleanerCard: View {
    @ObservedObject var model: CleanerModel

    var body: some View {
        Card {
            DetailHeading("Free up space") {
                switch model.phase {
                case .scanning, .cleaning:
                    ProgressView().controlSize(.small)
                case .scanned, .done:
                    Button("Look again") { model.scan() }.controlSize(.small)
                case .idle:
                    EmptyView()
                }
            }
            switch model.phase {
            case .idle:
                idle
            case .scanning:
                note("Adding up what can be removed…")
            case .scanned(let scan):
                results(scan)
            case .cleaning:
                note(model.mode == .trash ? "Moving to the Trash…" : "Deleting…")
            case .done(let report):
                summary(report)
            }
        }
    }

    private var idle: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Finds caches and old logs that are rebuilt or downloaded again when they are needed. It never looks at your documents, downloads, photos, mail or app data, and it leaves alone anything that belongs to an app that is open.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("See what can go") { model.scan() }
            DetailNote("Looking changes nothing. You choose what to remove afterwards.")
        }
    }

    @ViewBuilder private func results(_ scan: CleanerScan) -> some View {
        let sizes = Dictionary(scan.categories.map { ($0.categoryID, $0.bytes) }, uniquingKeysWith: { first, _ in first })
        let found = model.categories.filter { (sizes[$0.id] ?? 0) > 0 }
        if found.isEmpty {
            note("Nothing to remove. " + skippedText(scan))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(found) { category in
                    Toggle(isOn: binding(for: category.id)) {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(category.title).font(.system(size: 12))
                                Text(category.reason)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Text(DiskFormat.size(sizes[category.id] ?? 0))
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            let skipped = skippedText(scan)
            if !skipped.isEmpty { DetailNote(skipped) }
            Divider()
            actions
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Picker("When removing", selection: $model.mode) {
                Text("Move to the Trash").tag(CleanMode.trash)
                Text("Delete right away").tag(CleanMode.delete)
            }
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .disabled(model.confirming)
            Spacer()
            if model.confirming {
                Text(model.mode == .trash
                    ? "Move \(DiskFormat.size(model.chosenBytes)) to the Trash?"
                    : "Delete \(DiskFormat.size(model.chosenBytes))? This cannot be undone.")
                    .font(.system(size: 11, weight: .medium))
                Button("Cancel") { model.confirming = false }
                    .controlSize(.small)
                Button(model.mode == .trash ? "Move to Trash" : "Delete") { model.clean() }
                    .buttonStyle(.borderedProminent)
                    .tint(model.mode == .trash ? Color.accentColor : Color(nsColor: .systemRed))
                    .controlSize(.small)
            } else {
                Button("Clean \(DiskFormat.size(model.chosenBytes))…") { model.confirming = true }
                    .controlSize(.small)
                    .disabled(model.chosenItems.isEmpty)
            }
        }
    }

    @ViewBuilder private func summary(_ report: CleanReport) -> some View {
        let failed = report.failures.count
        VStack(alignment: .leading, spacing: 6) {
            Text(report.mode == .trash
                ? "Moved \(DiskFormat.size(report.freedBytes)) to the Trash."
                : "Deleted \(DiskFormat.size(report.freedBytes)).")
                .font(.system(size: 12, weight: .medium))
            if report.mode == .trash, report.freedBytes > 0 {
                HStack(spacing: 8) {
                    Text("The space comes back when you empty the Trash. Until then, anything can be put back.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Show the Trash") {
                        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"))
                    }
                    .controlSize(.small)
                }
            }
            if failed > 0 {
                DetailNote("\(failed) \(failed == 1 ? "item was" : "items were") left alone, for example because it changed since the look or its app had opened.")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// One line about what the look passed over, so a missing category is not a mystery.
    private func skippedText(_ scan: CleanerScan) -> String {
        var running = Set<String>()
        var unreadable = 0
        for skip in scan.skipped {
            switch skip.reason {
            case .appRunning(let app): running.insert(app)
            case .unreadable, .resolvesElsewhere: unreadable += 1
            }
        }
        var parts: [String] = []
        if !running.isEmpty {
            parts.append("Left alone because their apps are open: \(running.count) \(running.count == 1 ? "cache" : "caches").")
        }
        if unreadable > 0 {
            parts.append("\(unreadable) \(unreadable == 1 ? "folder" : "folders") could not be read.")
        }
        return parts.joined(separator: " ")
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding(
            get: { model.selected.contains(id) },
            set: { on in
                if on { model.selected.insert(id) } else { model.selected.remove(id) }
                model.confirming = false
            }
        )
    }
}
