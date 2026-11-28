import AppKit
import SwiftUI
import WamCore

/// Draws the menu bar meters, popover and settings with made-up numbers into PNG files.
/// Run with `--render-previews <folder>`. Nothing here touches real settings or closes anything.
enum PreviewRenderer {
    static func run(outputDirectory: String) {
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: outputDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let store = SettingsStore(persist: false)
        let log = ActivityLog(persist: false)
        let monitor = Monitor(store: store, log: log)
        log.add(LogEntry(kind: .auto, appName: "Music", bundleID: "com.apple.Music", method: .polite, succeeded: true, footprint: 412 << 20, detail: "93% used, pressure warning. Group: Close first."))
        log.add(LogEntry(kind: .auto, appName: "Example Browser", bundleID: nil, method: .force, succeeded: true, footprint: 3 << 30, detail: "98% used, pressure critical. Group: Close next."))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        for full in [false, true] {
            let suffix = full ? "" : "-basic"
            store.settings.showCPU = full
            store.settings.showBattery = full
            store.settings.showExtras = full
            renderMenuBar(to: directory.appendingPathComponent("menubar\(suffix).png"), settings: store.settings)
            renderPopovers(monitor: monitor, store: store, log: log, directory: directory, suffix: suffix)
            render(
                SettingsView(monitor: monitor, store: store, log: log),
                dark: false,
                to: directory.appendingPathComponent("settings-general\(suffix).png")
            )
        }

        // The cleaner looks in a pretend home folder built for the occasion, never the real one.
        let pretendHome = makePretendHome()
        let cleaner = CleanerModel(home: pretendHome, runningApps: { ["com.google.Chrome"] })
        cleaner.scanNow()
        for (section, name) in [(DetailSection.cpu, "details-cpu"), (.storage, "details-storage"), (.heat, "details-heat")] {
            let view = DetailsView(monitor: monitor, store: store, log: log, section: section, cleaner: cleaner)
            render(view, dark: false, to: directory.appendingPathComponent("\(name).png"))
        }
        // The cleaner sits below the fold of the Storage tab, so it gets a picture of its own.
        render(CleanerCard(model: cleaner).padding(16).frame(width: DetailsView.size.width), dark: false, to: directory.appendingPathComponent("details-cleaner.png"))
        try? FileManager.default.removeItem(at: pretendHome)
        for (tab, name) in [(1, "settings-autoclose"), (2, "settings-priorities"), (3, "settings-activity")] {
            let view = SettingsView(monitor: monitor, store: store, log: log, tab: tab)
            render(view, dark: false, to: directory.appendingPathComponent("\(name).png"))
        }
        print("Previews written to \(directory.path)")
    }

    private static func renderPopovers(monitor: Monitor, store: SettingsStore, log: ActivityLog, directory: URL, suffix: String) {
        for (name, severity, dark) in [("popover-calm", 0, false), ("popover-critical", 2, true)] {
            store.settings.mode = severity == 2 && store.settings.showExtras ? .armed : .off
            monitor.snapshot = sample(severity: severity, settings: store.settings)
            let view = PopoverView(monitor: monitor, store: store, log: log, openSettings: {})
            render(view, dark: dark, to: directory.appendingPathComponent("\(name)\(suffix).png"))
        }

        store.settings.mode = .off
        monitor.snapshot = sample(severity: 0, settings: store.settings)
        if let protected = monitor.snapshot.apps.first(where: { store.settings.isProtected(bundleID: $0.bundleID) }) {
            let view = PopoverView(monitor: monitor, store: store, log: log, openSettings: {}, confirmingPid: protected.pid)
            render(view, dark: true, to: directory.appendingPathComponent("popover-confirm\(suffix).png"))
        }
        render(
            PopoverView(monitor: monitor, store: store, log: log, openSettings: {}, startOnProcesses: true),
            dark: false,
            to: directory.appendingPathComponent("popover-processes\(suffix).png")
        )
    }

    // MARK: Fake data

    static func sample(severity: Int, settings: WamSettings) -> Snapshot {
        let gb: UInt64 = 1 << 30
        var snapshot = Snapshot()
        let usedShare: [Double] = [0.62, 0.93, 0.98]
        let total = 16 * gb
        let used = UInt64(Double(total) * usedShare[severity])
        snapshot.memory = MemorySample(
            total: total,
            app: used * 55 / 100,
            wired: used * 20 / 100,
            compressed: used * 25 / 100,
            cached: (total - used) * 70 / 100,
            free: (total - used) * 30 / 100,
            swapUsed: UInt64(severity) * 3 * gb + gb / 2,
            swapTotal: 8 * gb,
            pressure: [.normal, .warning, .critical][severity]
        )
        snapshot.battery = [
            BatterySample(percent: 90, isCharging: true, onAC: true, minutesRemaining: 24, power: BatteryPower(batteryWatts: 14.2, adapterWatts: 70, inputWatts: 36, systemWatts: 21.4)),
            BatterySample(percent: 18, isCharging: false, onAC: false, minutesRemaining: 41, power: BatteryPower(batteryWatts: -13.6)),
            BatterySample(percent: 7, isCharging: false, onAC: false, minutesRemaining: 12, power: BatteryPower(batteryWatts: -18.4)),
        ][severity]
        let cores: [Double] = [0.82, 0.64, 0.71, 0.33, 0.18, 0.09, 0.27, 0.12, 0.05, 0.02]
        snapshot.cpu = CPUSample(total: 0.34, user: 0.23, system: 0.11, perCore: cores)
        snapshot.cpuHistory = (0..<Snapshot.historyLength).map { 0.3 + 0.25 * sin(Double($0) / 4) + 0.1 * sin(Double($0) * 1.7) }
        snapshot.memoryHistory = (0..<Snapshot.historyLength).map {
            usedShare[severity] - 0.12 + 0.12 * Double($0) / Double(Snapshot.historyLength) + 0.01 * sin(Double($0))
        }
        snapshot.instantStage = [.calm, .soft, .hard][severity]
        snapshot.stage = snapshot.instantStage

        // Borrow names and icons from whatever the seeded groups contain.
        let rules = settings.groups.flatMap { group in group.apps.prefix(2) }
        let sizes: [UInt64] = [3200, 2100, 1400, 900, 640, 380, 210, 120]
        snapshot.apps = zip(rules, sizes).enumerated().map { index, pair in
            RunningApp(pid: pid_t(1000 + index), bundleID: pair.0.bundleID, name: pair.0.name, footprint: pair.1 << 20, isFrontmost: index == 1, isRegular: true)
        }
        .sorted { $0.footprint > $1.footprint }
        let first = snapshot.apps.first
        snapshot.processes = [
            RunningProcess(pid: 2001, name: "example-model-runner", footprint: 2900 << 20, treeFootprint: 2900 << 20),
            RunningProcess(pid: 2002, name: "Browser Helper (Renderer)", footprint: 1300 << 20, treeFootprint: 1300 << 20, ownerPid: first?.pid, ownerName: first?.name),
            RunningProcess(pid: 2003, name: "node", footprint: 940 << 20, treeFootprint: 1200 << 20, ownerPid: first?.pid, ownerName: "Terminal"),
            RunningProcess(pid: 2004, name: "WindowServer", footprint: 610 << 20, treeFootprint: 610 << 20, isProtected: true),
            RunningProcess(pid: first?.pid ?? 2005, name: first?.name ?? "App", footprint: 480 << 20, treeFootprint: 3200 << 20, ownerPid: first?.pid, ownerName: first?.name, isAppMain: true),
            RunningProcess(pid: 2006, name: "python3.12", footprint: 350 << 20, treeFootprint: 350 << 20, ownerPid: first?.pid, ownerName: "Terminal"),
            RunningProcess(pid: 2007, name: "mds_stores", footprint: 220 << 20, treeFootprint: 220 << 20, isProtected: true),
        ]
        snapshot.queue = TriagePlanner.queue(settings: settings, apps: snapshot.apps, processes: snapshot.processes, selfBundleID: AppPaths.bundleID)
        fillCPUUsers(&snapshot)
        fillStorage(&snapshot)
        fillHeat(&snapshot, hot: severity == 2)
        return snapshot
    }

    /// A throwaway folder laid out like a home folder with a few caches in it, for the cleaner preview.
    private static func makePretendHome() -> URL {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent("wam-preview-home-\(UUID().uuidString)", isDirectory: true)
        let megabyte = 1 << 20
        let files: [(path: String, bytes: Int, daysOld: Int)] = [
            ("Library/Developer/Xcode/DerivedData/Example-abc/Build/objects.bin", 23 * megabyte, 2),
            ("Library/Caches/Homebrew/downloads/example-1.2.tar.gz", 9 * megabyte, 12),
            ("Library/Caches/pip/http/a/b/wheel.bin", 5 * megabyte, 20),
            (".npm/_cacache/content-v2/sha512/aa/package.tgz", 3 * megabyte, 5),
            ("Library/Caches/Google/Chrome/Default/Cache/data_1", 4 * megabyte, 1),
            ("Library/Caches/org.example.Editor/thumbnails.db", 6 * megabyte, 9),
            ("Library/Logs/Example/old.log", megabyte / 2, 90),
            ("Library/Logs/Example/today.log", megabyte / 4, 0),
        ]
        for file in files {
            let url = home.appendingPathComponent(file.path)
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Noise, so the disk cannot store it as nothing.
            var bytes = [UInt8](repeating: 0, count: file.bytes)
            var noise: UInt64 = 0x9E37_79B9_7F4A_7C15
            for index in stride(from: 0, to: bytes.count, by: 4096) {
                noise = noise &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes[index] = UInt8(truncatingIfNeeded: noise >> 33)
            }
            try? Data(bytes).write(to: url)
            let date = Date().addingTimeInterval(-Double(file.daysOld) * 86_400)
            try? manager.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        return home
    }

    /// Temperatures now and over a made-up hour with one hot spell, and a few past spells of throttling.
    private static func fillHeat(_ snapshot: inout Snapshot, hot: Bool) {
        let now = Date()
        var timeline = TemperatureHistory(capacity: 600)
        var latest = TemperatureHeadlines()
        var level = ThrottleLevel.none
        for step in 0..<600 {
            let time = Double(step)
            // Warm, then a hard job that pushes the CPU into throttling, then cooling off.
            let effort = step > 380 && step < 500 ? 1.0 : (step >= 500 && !hot ? max(0, 1 - (time - 500) / 25) : (hot && step >= 500 ? 1.0 : 0.0))
            let cpu = 58 + 9 * sin(time / 37) + 46 * effort + 2 * sin(time / 3)
            level = step > 392 && step < 515 ? (step > 430 && step < 505 ? .moderate : .light) : (hot && step >= 515 ? .moderate : .none)
            latest = TemperatureHeadlines(
                cpuDetail: CPUTemperature(hottest: cpu, average: cpu - 13, sensorCount: 12),
                gpu: cpu - 16 - 4 * effort,
                battery: 31 + 3.5 * Double(step) / 600 + 0.3 * sin(time / 50),
                enclosure: 29 + 5 * Double(step) / 600 + 2 * effort,
                ssd: 38 + 6 * effort + 2 * sin(time / 80)
            )
            timeline.append(now.addingTimeInterval((time - 599) * 6), headlines: latest, level: level)
        }
        snapshot.heatTimeline = timeline
        snapshot.temperatures = latest
        snapshot.throttle = ThrottleReading(thermalState: level == .none ? 0 : 1, pressure: level == .none ? .nominal : .heavy)

        let day: TimeInterval = 86_400
        func spell(_ ago: TimeInterval, _ length: TimeInterval, _ cpu: Double, _ highest: ThrottleLevel) -> ThrottleEpisode {
            ThrottleEpisode(
                start: now.addingTimeInterval(-ago), end: now.addingTimeInterval(-ago + length), highestLevel: highest,
                atStart: ThrottleTemperatures(cpu: cpu, enclosure: 33.5, battery: 34),
                peak: ThrottleTemperatures(cpu: cpu + 3, enclosure: 36, battery: 35)
            )
        }
        let tracker = ThrottleTracker(episodes: [
            spell(3 * day, 310, 101, .light), spell(2 * day + 4000, 95, 104, .light),
            spell(day + 9000, 840, 103, .moderate), spell(20 * 60, 740, 102, .moderate),
        ])
        snapshot.throttleEpisodes = tracker.allEpisodes
        snapshot.throttleOnset = tracker.onsetSummary()
        snapshot.sensors = [
            TemperatureSensor(name: "CPU core 1", role: .cpu, celsius: latest.cpu ?? 60, source: .smc),
            TemperatureSensor(name: "Battery cell 1", role: .battery, celsius: latest.battery ?? 33, source: .smc),
        ]
    }

    /// Drives, disk speed and swap, with an hour of made-up reading and writing.
    private static func fillStorage(_ snapshot: inout Snapshot) {
        let gigabyte: UInt64 = 1_000_000_000
        snapshot.volumes = [
            DiskVolume(name: "Macintosh HD", mountPath: "/", totalBytes: 494 * gigabyte, availableBytes: 61 * gigabyte, freeBytes: 48 * gigabyte, isStartup: true, isInternal: true),
            DiskVolume(name: "Backup", mountPath: "/Volumes/Backup", totalBytes: 2000 * gigabyte, availableBytes: 1310 * gigabyte, freeBytes: 1310 * gigabyte, isInternal: false, isEjectable: true),
        ]
        let now = Date()
        snapshot.diskTimeline = (0..<900).map { step in
            let time = Double(step)
            let burst = step > 610 && step < 680 ? 310_000_000.0 : 0
            return DiskPoint(
                date: now.addingTimeInterval((time - 899) * 2),
                read: max(0, 14_000_000 + 11_000_000 * sin(time / 31) + burst * 0.45 + 6_000_000 * sin(time / 3.3)),
                write: max(0, 6_000_000 + 5_000_000 * sin(time / 17 + 1) + burst + 2_000_000 * sin(time / 2.1))
            )
        }
        let last = snapshot.diskTimeline?.last
        snapshot.disk = DiskIOSample(readPerSecond: last?.read, writePerSecond: last?.write, totalRead: 1_240 * gigabyte, totalWritten: 812 * gigabyte, driveCount: 2)
        snapshot.swap = SwapUsage(
            usedBytes: snapshot.memory.swapUsed, allocatedBytes: snapshot.memory.swapTotal,
            freeBytes: snapshot.memory.swapTotal - snapshot.memory.swapUsed, isEncrypted: true, fileCount: 8, bytesOnDisk: snapshot.memory.swapTotal
        )
    }

    /// Who is using the CPU, now and over a made-up hour, built from the made-up apps.
    private static func fillCPUUsers(_ snapshot: inout Snapshot) {
        let cores = Double(snapshot.cpu.perCore.count)
        var cast: [(consumer: CPUConsumer, bundleID: String?, wave: Double, swing: Double)] = []
        let levels: [Double] = [138, 71, 42, 24, 11, 6.4]
        for (index, app) in snapshot.apps.prefix(4).enumerated() {
            let consumer = CPUConsumer(id: CPUConsumer.appID(name: app.name), name: app.name, kind: .app, pid: app.pid, processCount: [14, 6, 3, 1][index], percent: levels[index])
            cast.append((consumer, app.bundleID, Double(index) * 1.9, [0.55, 0.8, 0.35, 0.6][index]))
        }
        cast.append((CPUConsumer(id: CPUConsumer.processID(name: "WindowServer"), name: "WindowServer", kind: .process, pid: nil, processCount: 1, percent: 31), nil, 0.7, 0.25))
        cast.append((CPUConsumer(id: CPUConsumer.processID(name: "example-model-runner"), name: "example-model-runner", kind: .process, pid: 2001, processCount: 1, percent: 18), nil, 4.1, 0.9))
        cast.append((CPUConsumer(id: CPUConsumer.unattributedID, name: CPUConsumer.unattributedName, kind: .unattributed, pid: nil, processCount: 0, percent: 9), nil, 2.6, 0.3))

        snapshot.cpuUsers = cast.map { member in
            CPUUser(
                consumer: member.consumer, bundleID: member.bundleID, footprint: 0,
                isProtected: member.consumer.name == "WindowServer", canQuit: member.consumer.pid != nil && member.consumer.name != "WindowServer"
            )
        }
        .sorted { $0.consumer.percent > $1.consumer.percent }

        var timeline = CPUHistory(capacity: 600, topCount: 10)
        let now = Date()
        for step in 0..<600 {
            let time = Double(step)
            // A quiet stretch, a busy middle and a spike near the end, so the chart has a shape to read.
            let busy = 0.55 + 0.45 * sin(time / 70) + (step > 470 && step < 520 ? 0.9 : 0)
            let consumers = cast.map { member -> CPUConsumer in
                var consumer = member.consumer
                consumer.percent = max(0, member.consumer.percent * (0.5 + busy * (0.5 + member.swing * sin(time / 23 + member.wave))))
                return consumer
            }
            let total = min(cores * 100, consumers.reduce(0) { $0 + $1.percent } + 12 + 6 * sin(time / 9))
            timeline.append(date: now.addingTimeInterval((time - 599) * 6), totalPercent: total, consumers: consumers)
        }
        snapshot.cpuTimeline = timeline
    }

    // MARK: Rendering

    private static func render<V: View>(_ view: V, dark: Bool, to url: URL) {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        hosting.appearance = appearance
        let size = hosting.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// Every style at every severity, on a light and a dark strip, enlarged so details are visible.
    private static func renderMenuBar(to url: URL, settings: WamSettings) {
        let scale: CGFloat = 4
        let rowHeight: CGFloat = 26
        var rows: [(NSImage, Bool)] = []
        for dark in [false, true] {
            for style in MenuBarStyle.allCases {
                let graphs: [CPUGraphStyle] = settings.showCPU && style != .compact ? CPUGraphStyle.allCases : [.history]
                for graph in graphs {
                    for severity in 0...2 {
                        var variant = settings
                        variant.menuBarStyle = style
                        variant.cpuGraphStyle = graph
                        let image = MenuBarRenderer.image(snapshot: sample(severity: severity, settings: settings), settings: variant, dark: dark)
                        rows.append((image.isTemplate ? tinted(image, dark ? .white : .black) : image, dark))
                    }
                }
            }
        }
        let columns = 3
        let cellWidth: CGFloat = 200
        let rowCount = Int(ceil(Double(rows.count) / Double(columns)))
        let pixelsWide = Int(cellWidth * CGFloat(columns) * scale)
        let pixelsHigh = Int(rowHeight * CGFloat(rowCount) * scale)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return }
        bitmap.size = NSSize(width: cellWidth * CGFloat(columns), height: rowHeight * CGFloat(rowCount))

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        for (index, row) in rows.enumerated() {
            let column = index % columns
            let line = index / columns
            let cell = NSRect(
                x: CGFloat(column) * cellWidth,
                y: bitmap.size.height - CGFloat(line + 1) * rowHeight,
                width: cellWidth,
                height: rowHeight
            )
            (row.1 ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.9, alpha: 1)).setFill()
            cell.fill()
            let size = row.0.size
            row.0.draw(in: NSRect(x: cell.minX + 10, y: cell.midY - size.height / 2, width: size.width, height: size.height))
        }
        NSGraphicsContext.restoreGraphicsState()
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceIn)
            return true
        }
    }
}
