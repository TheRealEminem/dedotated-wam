import AppKit
import Foundation
import UserNotifications
import WamCore

/// One line of the "who is using the CPU" list, with what the UI needs to offer a quit button.
struct CPUUser: Identifiable {
    var consumer: CPUConsumer
    var bundleID: String?
    /// Memory of the app or process, when known. Only used for the activity log.
    var footprint: UInt64
    var isProtected: Bool
    /// False for groups, for the unattributed remainder, and for processes this user cannot end.
    var canQuit: Bool
    var id: String { consumer.id }
}

/// Disk speed at one moment, in bytes per second.
struct DiskPoint {
    var date: Date
    var read: Double
    var write: Double
}

/// Everything the UI shows, captured at one moment.
struct Snapshot {
    static let historyLength = 60

    var cpu = CPUSample()
    var memory = MemorySample(total: MemorySampler.physicalMemory)
    /// Nil on Macs without a battery.
    var battery: BatterySample?
    /// Running apps, biggest first.
    var apps: [RunningApp] = []
    /// The biggest individual processes, plus any that a rule names.
    var processes: [RunningProcess] = []
    /// Who is using the CPU, biggest first, as of the last process scan. Percent of one core.
    var cpuUsers: [CPUUser] = []
    /// Who used the CPU over the last hour. Only filled while the details window is open.
    var cpuTimeline: CPUHistory?
    /// Read and write speed since the previous sample, and the running totals. Nil when no drive can be read.
    var disk: DiskIOSample?
    /// The startup disk first, then any other local drives.
    var volumes: [DiskVolume] = []
    /// Only filled while the details window is open.
    var swap: SwapUsage?
    var diskTimeline: [DiskPoint]?
    /// The headline temperatures. Nil on a Mac that reports none.
    var temperatures: TemperatureHeadlines?
    /// Whether macOS is holding the Mac back because of heat, and how hard.
    var throttle: ThrottleReading?
    /// The next four are only filled while the details window is open.
    var sensors: [TemperatureSensor] = []
    var heatTimeline: TemperatureHistory?
    /// Spells of throttling, oldest first, the current one last.
    var throttleEpisodes: [ThrottleEpisode] = []
    /// How hot the CPU has been when throttling began.
    var throttleOnset: ThrottleOnsetSummary?
    var cpuHistory: [Double] = []
    var memoryHistory: [Double] = []
    /// Where memory is right now.
    var instantStage: TriageStage = .calm
    /// Where memory has been for long enough to act on.
    var stage: TriageStage = .calm
    /// What would be closed, in order.
    var queue: [Candidate] = []

    /// 0 calm, 1 tight, 2 critical. Drives the colour of the meters.
    var severity: Int {
        if memory.pressure >= .critical || instantStage == .hard { return 2 }
        if memory.pressure >= .warning || instantStage == .soft { return 1 }
        return 0
    }
}

/// Samples the system on its own high-priority queue and runs the triage engine there, so
/// closing apps does not depend on the UI being responsive.
final class Monitor: ObservableObject {
    @Published var snapshot = Snapshot()
    /// Called on the main thread after every sample.
    var onTick: ((Snapshot) -> Void)?

    private let store: SettingsStore
    private let log: ActivityLog
    private let queue = DispatchQueue(label: "com.dedotatedwam.monitor", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var interval: Double = 0

    // Touched only on `queue`.
    private let cpuSampler = CPUSampler()
    private var engine = TriageEngine()
    private var cpuHistory: [Double] = []
    private var memoryHistory: [Double] = []
    private var apps: [RunningApp] = []
    private var processes: [RunningProcess] = []
    private var lastAppScan = Date.distantPast
    private var lastFrontmost: pid_t = 0
    private var battery: BatterySample?
    private var lastBatteryRead = Date.distantPast
    /// How many open views want fresh lists on every tick (popover, settings, details).
    private var detailedViews = 0
    private var detailed: Bool { detailedViews > 0 }
    /// True while the details window is open: the heavier readings are taken on every tick.
    private var watchingDetails = false
    private var cpuTracker = ProcessCPUTracker()
    private var cpuTrackerPrimed = false
    private var cpuUsers: [CPUUser] = []
    /// One sample every six seconds, so 600 is an hour.
    private var cpuTimeline = CPUHistory(capacity: 600, topCount: 10)
    private var lastCPUTimelineSample = Date.distantPast
    /// The machine's load since the last process scan, so it covers the same stretch as the per-process figures.
    /// Opened on first use, on the monitor's queue: it costs a few milliseconds and a little memory.
    private var temperatureSampler: TemperatureSampler?
    private let throttleSampler = ThrottleSampler()
    private var temperatures: TemperatureHeadlines?
    private var sensors: [TemperatureSensor] = []
    private var throttle: ThrottleReading?
    /// One point every six seconds, so 600 is an hour.
    private var heatTimeline = TemperatureHistory(capacity: 600)
    private var lastTemperatureRead = Date.distantPast
    private var lastSensorList = Date.distantPast
    private var lastHeatTimelineSample = Date.distantPast
    private var throttleTracker: ThrottleTracker
    private let throttleStore: ThrottleStore
    private let diskIO = DiskIOSampler()
    private var disk: DiskIOSample?
    /// One point per tick; 1800 is an hour at the usual two seconds.
    private var diskTimeline: [DiskPoint] = []
    private var volumes: [DiskVolume] = []
    private var lastVolumeRead = Date.distantPast
    private var swap: SwapUsage?
    private var lastSwapRead = Date.distantPast
    private var machineLoadSum = 0.0
    private var machineLoadTime = 0.0
    private var lastTick: Date?

    /// - Parameter throttleStore: where past spells of throttling are kept. The default keeps them
    ///   in memory only, which is what previews, the drill and one-off readouts want.
    init(store: SettingsStore, log: ActivityLog, throttleStore: ThrottleStore = ThrottleStore(persist: false)) {
        self.store = store
        self.log = log
        self.throttleStore = throttleStore
        throttleTracker = ThrottleTracker(episodes: throttleStore.load())
    }

    func start() {
        queue.async { [self] in
            _ = cpuSampler.sample() // Prime the tick counters.
            schedule(interval: store.current.refreshSeconds)
        }
    }

    /// While the popover is open the app list is refreshed on every tick.
    func setDetailed(_ value: Bool) {
        queue.async { [self] in
            detailedViews = max(0, detailedViews + (value ? 1 : -1))
            if value { tick() }
        }
    }

    func setWatchingDetails(_ value: Bool) {
        queue.async { [self] in
            watchingDetails = value
            if value { tick() }
        }
    }

    private func schedule(interval newInterval: Double) {
        timer?.cancel()
        interval = max(0.5, newInterval)
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 0.3, repeating: interval, leeway: .milliseconds(100))
        source.setEventHandler { [weak self] in self?.tick() }
        source.resume()
        timer = source
    }

    private func tick() {
        let settings = store.current
        let now = Date()
        let cpu = cpuSampler.sample()
        let memory = MemorySampler.sample()

        // The battery moves slowly; reading it every few seconds is plenty.
        if now.timeIntervalSince(lastBatteryRead) >= 6 {
            var reading = BatterySampler.sample()
            let smoothed = reading?.power?.smoothed(after: battery?.power)
            reading?.power = smoothed
            battery = reading
            lastBatteryRead = now
        }

        cpuHistory.append(cpu.total)
        memoryHistory.append(memory.usedFraction)
        if cpuHistory.count > Snapshot.historyLength { cpuHistory.removeFirst(cpuHistory.count - Snapshot.historyLength) }
        if memoryHistory.count > Snapshot.historyLength { memoryHistory.removeFirst(memoryHistory.count - Snapshot.historyLength) }

        // Walking every process is the expensive part, so it only runs every tick when it matters.
        let instant = TriagePlanner.instantStage(settings: settings, memory: memory)
        sampleStorage(now: now)
        sampleHeat(now: now)

        if let lastTick {
            let elapsed = max(0, now.timeIntervalSince(lastTick))
            machineLoadSum += cpu.total * elapsed
            machineLoadTime += elapsed
        }
        lastTick = now
        if detailed || instant >= .soft || now.timeIntervalSince(lastAppScan) >= 6 {
            let result = scanEverything(settings: settings)
            apps = result.apps
            processes = result.processes
            lastAppScan = now
            sampleCPUUsers(from: result, cores: cpu.perCore.count, settings: settings, now: now)
        }

        let decision = engine.tick(now: now, settings: settings, memory: memory, apps: apps, processes: processes, selfBundleID: AppPaths.bundleID)
        act(on: decision, memory: memory, settings: settings)

        let snapshot = Snapshot(
            cpu: cpu,
            memory: memory,
            battery: battery,
            apps: apps,
            processes: processes,
            cpuUsers: cpuUsers,
            cpuTimeline: watchingDetails ? cpuTimeline : nil,
            disk: disk,
            volumes: volumes,
            swap: watchingDetails ? swap : nil,
            diskTimeline: watchingDetails ? diskTimeline : nil,
            temperatures: temperatures,
            throttle: throttle,
            sensors: watchingDetails ? sensors : [],
            heatTimeline: watchingDetails ? heatTimeline : nil,
            throttleEpisodes: watchingDetails ? throttleTracker.allEpisodes : [],
            throttleOnset: watchingDetails ? throttleTracker.onsetSummary() : nil,
            cpuHistory: cpuHistory,
            memoryHistory: memoryHistory,
            instantStage: instant,
            stage: engine.sustainedStage(now: now, settings: settings),
            queue: TriagePlanner.queue(settings: settings, apps: apps, processes: processes, selfBundleID: AppPaths.bundleID)
        )
        DispatchQueue.main.async { [weak self] in
            self?.snapshot = snapshot
            self?.onTick?(snapshot)
        }

        if settings.refreshSeconds != interval, settings.refreshSeconds >= 0.5 {
            schedule(interval: settings.refreshSeconds)
        }
    }

    /// Apps only, for callers that do not need the per-process view.
    func scanApps() -> [RunningApp] {
        scan(settings: store.current).apps
    }

    /// Whether the Mac is being held back for heat on every tick (it is nearly free), temperatures
    /// every six seconds, and at once when the throttling changes, so the record of "how hot was it
    /// when throttling began" is taken at that moment.
    private func sampleHeat(now: Date) {
        let reading = throttleSampler.read()
        let changed = reading.level != throttle?.level
        throttle = reading

        if changed || now.timeIntervalSince(lastTemperatureRead) >= (watchingDetails ? 2 : 6) {
            let sampler = temperatureSampler ?? TemperatureSampler()
            temperatureSampler = sampler
            // Listing every sensor is the slow read, so only for the open details window.
            let listAll = watchingDetails && now.timeIntervalSince(lastSensorList) >= 6
            let sample = sampler.sample(listAll ? .allSensors : .headlines)
            temperatures = sample.headlines.isEmpty ? nil : sample.headlines
            if listAll {
                sensors = sample.sensors
                lastSensorList = now
            }
            lastTemperatureRead = now
        }
        if !watchingDetails, !sensors.isEmpty { sensors = [] }

        if let temperatures, now.timeIntervalSince(lastHeatTimelineSample) >= 5.5 {
            heatTimeline.append(now, headlines: temperatures, level: reading.level)
            lastHeatTimelineSample = now
        }
        let events = throttleTracker.record(now, temperatures: ThrottleTemperatures(temperatures ?? TemperatureHeadlines()), level: reading.level)
        if events.contains(where: { if case .ended = $0 { return true } else { return false } }) {
            throttleStore.save(throttleTracker.episodes)
        }
    }

    /// Disk speed on every tick (it is one cheap read), free space and swap much less often.
    private func sampleStorage(now: Date) {
        disk = diskIO.sample()
        if let read = disk?.readPerSecond, let write = disk?.writePerSecond {
            diskTimeline.append(DiskPoint(date: now, read: read, write: write))
            if diskTimeline.count > 1800 { diskTimeline.removeFirst(diskTimeline.count - 1800) }
        }
        if now.timeIntervalSince(lastVolumeRead) >= (watchingDetails ? 10 : 60) {
            volumes = VolumeReader.volumes()
            lastVolumeRead = now
        }
        if watchingDetails, now.timeIntervalSince(lastSwapRead) >= 6 {
            swap = SwapReader.read()
            lastSwapRead = now
        }
    }

    /// Works out who used the CPU since the previous scan, and adds to the hour of history.
    private func sampleCPUUsers(from scan: ProcessScan, cores: Int, settings: WamSettings, now: Date) {
        var entries = scan.entries
        let endable = Set(entries.map(\.pid))
        // Root's processes (WindowServer and friends) are invisible to the scan. `ps` can name them,
        // at the price of starting a process, so only while someone is looking at the details.
        if watchingDetails, let extra = PSCPUSource.read(timeout: 1) {
            entries = ProcessCPU.merging(entries, with: extra)
        }
        let usage = cpuTracker.update(entries: entries, at: now)
        let machine = machineLoadTime > 0 ? machineLoadSum / machineLoadTime * Double(max(1, cores)) * 100 : nil
        machineLoadSum = 0
        machineLoadTime = 0
        // The first pass has nothing to compare with: every process would read zero.
        guard cpuTrackerPrimed else {
            cpuTrackerPrimed = true
            return
        }
        let consumers = ProcessCPU.consumers(processes: entries, usage: usage, units: scan.units, owners: scan.owners, machinePercent: machine)

        let appsByPid = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let processesByPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        cpuUsers = consumers.prefix(14).map { consumer in
            guard let pid = consumer.pid, endable.contains(pid), pid != getpid() else {
                return CPUUser(consumer: consumer, bundleID: nil, footprint: 0, isProtected: false, canQuit: false)
            }
            if consumer.isApp {
                let app = appsByPid[pid]
                return CPUUser(
                    consumer: consumer, bundleID: app?.bundleID, footprint: app?.footprint ?? 0,
                    isProtected: settings.isProtected(bundleID: app?.bundleID), canQuit: true
                )
            }
            let known = processesByPid[pid]
            return CPUUser(
                consumer: consumer, bundleID: nil, footprint: known?.footprint ?? 0,
                isProtected: known?.isProtected ?? ProcessCatalog.isProtected(name: consumer.name, path: ProcessScanner.path(of: pid)),
                canQuit: true
            )
        }

        if now.timeIntervalSince(lastCPUTimelineSample) >= 5.5 {
            cpuTimeline.append(date: now, totalPercent: machine ?? consumers.reduce(0) { $0 + $1.percent }, consumers: consumers)
            lastCPUTimelineSample = now
        }
    }

    /// One pass over every process, read two ways: rolled up into apps, and one by one.
    func scan(settings: WamSettings) -> (apps: [RunningApp], processes: [RunningProcess]) {
        let result = scanEverything(settings: settings)
        return (result.apps, result.processes)
    }

    /// What one pass over the processes yields, kept together for the readings built on top of it.
    struct ProcessScan {
        var apps: [RunningApp]
        var processes: [RunningProcess]
        var entries: [ProcessEntry]
        var units: [pid_t: Bool]
        var owners: [pid_t: ProcessOwner]
    }

    private func scanEverything(settings: WamSettings) -> ProcessScan {
        let running = NSWorkspace.shared.runningApplications
        let ownPid = ProcessInfo.processInfo.processIdentifier
        // When our own popover is in front, the app the user was just in is the one to protect.
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != ownPid {
            lastFrontmost = front
        }

        var units: [pid_t: Bool] = [:]
        for app in running where app.activationPolicy != .prohibited {
            units[app.processIdentifier] = app.activationPolicy == .regular
        }
        let entries = ProcessScanner.scan()
        let totals = ProcessScanner.footprintByApp(processes: entries, units: units)

        var apps: [RunningApp] = []
        var owners: [pid_t: ProcessOwner] = [:]
        apps.reserveCapacity(totals.count)
        for app in running {
            let pid = app.processIdentifier
            guard let footprint = totals[pid] else { continue }
            let name = app.localizedName ?? app.bundleIdentifier ?? "pid \(pid)"
            owners[pid] = ProcessOwner(name: name, isFrontmost: pid == lastFrontmost)
            apps.append(RunningApp(
                pid: pid,
                bundleID: app.bundleIdentifier,
                name: name,
                footprint: footprint,
                isFrontmost: pid == lastFrontmost,
                isRegular: app.activationPolicy == .regular
            ))
        }
        apps.sort { $0.footprint != $1.footprint ? $0.footprint > $1.footprint : $0.pid < $1.pid }

        var ruleNames = Set<String>()
        for group in settings.groups {
            for rule in group.apps {
                if let name = rule.processName { ruleNames.insert(name.lowercased()) }
            }
        }
        let processes = ProcessScanner.describe(processes: entries, units: units, owners: owners, ruleNames: ruleNames, top: 40)
        return ProcessScan(apps: apps, processes: processes, entries: entries, units: units, owners: owners)
    }

    private func act(on decision: TriageDecision, memory: MemorySample, settings: WamSettings) {
        let reading = "\(memory.usedPercent)% used, pressure \(memory.pressure.label.lowercased())"
        switch decision {
        case .none:
            return
        case .close(let candidate, let method):
            let succeeded = Closer.close(pid: candidate.app.pid, method: method)
            log.add(LogEntry(
                kind: .auto,
                appName: candidate.app.name,
                bundleID: candidate.app.bundleID,
                method: method,
                succeeded: succeeded,
                footprint: candidate.app.footprint,
                detail: "\(reading). Group: \(candidate.groupName)."
            ))
            if settings.notify {
                Notifier.post(
                    title: "\(method.verb) \(candidate.app.name)",
                    body: "Memory was running short (\(reading)). It was using \(ByteFormat.string(candidate.app.footprint))."
                )
            }
        case .wouldClose(let candidate, let method):
            log.add(LogEntry(
                kind: .wouldClose,
                appName: candidate.app.name,
                bundleID: candidate.app.bundleID,
                method: method,
                succeeded: true,
                footprint: candidate.app.footprint,
                detail: "\(reading). Warn only, nothing was closed."
            ))
            if settings.notify {
                Notifier.post(
                    title: "Memory is running short",
                    body: "\(reading). First to go would be \(candidate.app.name) (\(ByteFormat.string(candidate.app.footprint))). Auto-close is set to warn only."
                )
            }
        }
    }
}

// MARK: - Closing

enum Closer {
    /// Returns true if the request was delivered. A polite quit can still be refused by the app.
    @discardableResult
    static func close(pid: pid_t, method: CloseMethod) -> Bool {
        guard pid > 1, pid != ProcessInfo.processInfo.processIdentifier else { return false }
        let app = NSRunningApplication(processIdentifier: pid)
        switch method {
        case .polite:
            return app?.terminate() ?? (kill(pid, SIGTERM) == 0)
        case .force:
            if app?.forceTerminate() == true { return true }
            return kill(pid, SIGKILL) == 0
        }
    }
}

// MARK: - Notifications

enum Notifier {
    /// Notifications need a real app bundle; running the bare binary skips them.
    private static let available = Bundle.main.bundleIdentifier != nil

    static func requestPermission() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
