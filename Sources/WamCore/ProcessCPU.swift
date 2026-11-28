import Darwin
import Foundation

// MARK: - Per-process usage

/// Turns successive scans into CPU usage per process.
///
/// Percentages are of one core, the way Activity Monitor shows them: 100 is one core fully busy,
/// and a busy process on a ten-core Mac can reach 1000.
public struct ProcessCPUTracker: Sendable {
    private var previousTimes: [pid_t: UInt64] = [:]
    private var previousDate: Date?

    public init() {}

    /// Usage of each process since the previous update. A pid seen for the first time gets 0, and
    /// so does every pid when there is no earlier update or the clock did not move forward.
    public mutating func update(entries: [ProcessEntry], at date: Date) -> [pid_t: Double] {
        var times: [pid_t: UInt64] = [:]
        times.reserveCapacity(entries.count)
        for entry in entries { times[entry.pid] = entry.cpuTime }
        return update(cpuTimes: times, at: date)
    }

    /// Same as `update(entries:at:)` for a bare map of pid to cumulative CPU time in nanoseconds.
    public mutating func update(cpuTimes: [pid_t: UInt64], at date: Date) -> [pid_t: Double] {
        defer {
            // Replacing the map also forgets every pid that has gone.
            previousTimes = cpuTimes
            previousDate = date
        }
        var usage: [pid_t: Double] = [:]
        usage.reserveCapacity(cpuTimes.count)
        let interval = previousDate.map { date.timeIntervalSince($0) } ?? 0
        guard interval > 0 else {
            for pid in cpuTimes.keys { usage[pid] = 0 }
            return usage
        }
        let intervalNanoseconds = interval * 1_000_000_000
        for (pid, now) in cpuTimes {
            // A pid that is new, or whose time went backwards (a reused pid), starts from here.
            guard let before = previousTimes[pid], now >= before else {
                usage[pid] = 0
                continue
            }
            usage[pid] = Double(now - before) / intervalNanoseconds * 100
        }
        return usage
    }
}

// MARK: - Consumers

/// Something using the CPU, as the UI lists it: an app with its helpers, a lone process, or the
/// part of the machine's load that could not be attributed to anything this user can see.
public struct CPUConsumer: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case app
        case process
        /// Other users' processes, the kernel, and anything else the scan could not see.
        case unattributed
    }

    /// Stable across samples and pid changes: "app:<name>", "process:<name>" or "unattributed".
    public var id: String
    public var name: String
    public var kind: Kind
    /// The pid to act on when this is one thing that could be quit: the app's main process, or a
    /// process that is alone under its name. Nil for a group of same-named processes and for the remainder.
    public var pid: pid_t?
    /// How many processes are added together here (0 for the remainder).
    public var processCount: Int
    /// Percent of one core.
    public var percent: Double

    public var isApp: Bool { kind == .app }

    public init(id: String, name: String, kind: Kind, pid: pid_t?, processCount: Int, percent: Double) {
        self.id = id
        self.name = name
        self.kind = kind
        self.pid = pid
        self.processCount = processCount
        self.percent = percent
    }

    public static let unattributedID = "unattributed"
    public static let unattributedName = "System and other users"

    public static func appID(name: String) -> String { "app:\(name)" }
    public static func processID(name: String) -> String { "process:\(name)" }
}

public enum ProcessCPU {
    /// The whole machine's load from `CPUSampler`, in the same units as the trackers: percent of one
    /// core, so a fully busy ten-core Mac is 1000. 0 until the sampler has two readings.
    public static func machinePercent(from sample: CPUSample) -> Double {
        max(0, sample.total) * Double(sample.perCore.count) * 100
    }

    /// Rolls per-process usage up into what the UI lists, biggest first.
    ///
    /// - Parameters:
    ///   - processes: the scan the usage was computed from.
    ///   - usage: from `ProcessCPUTracker.update`. Processes missing from it count as 0.
    ///   - units: pids of running apps mapped to whether each is a regular (Dock) app, as for `footprintByApp`.
    ///   - owners: app names, as for `describe`.
    ///   - machinePercent: the whole machine's load over the same interval (see `machinePercent(from:)`).
    ///     When given, whatever it exceeds the attributed total by becomes one "System and other users"
    ///     consumer. It is never negative and is left out when nothing is left over.
    /// - Returns: every consumer above 0%, sorted by percent, then name.
    public static func consumers(
        processes: [ProcessEntry],
        usage: [pid_t: Double],
        units: [pid_t: Bool],
        owners: [pid_t: ProcessOwner],
        machinePercent: Double? = nil
    ) -> [CPUConsumer] {
        var byPid: [pid_t: ProcessEntry] = [:]
        byPid.reserveCapacity(processes.count)
        for process in processes { byPid[process.pid] = process }

        var byID: [String: CPUConsumer] = [:]
        var attributed = 0.0
        for process in processes {
            let percent = max(0, usage[process.pid] ?? 0)
            attributed += percent
            if let ownerPid = ProcessScanner.owner(of: process, byPid: byPid, units: units) {
                let name = owners[ownerPid]?.name ?? byPid[ownerPid]?.name ?? "pid \(ownerPid)"
                let id = CPUConsumer.appID(name: name)
                if var existing = byID[id] {
                    existing.percent += percent
                    existing.processCount += 1
                    // Two running copies of an app share a name; there is then no single pid to quit.
                    if existing.pid != ownerPid { existing.pid = nil }
                    byID[id] = existing
                } else {
                    byID[id] = CPUConsumer(id: id, name: name, kind: .app, pid: ownerPid, processCount: 1, percent: percent)
                }
            } else {
                let id = CPUConsumer.processID(name: process.name)
                if var existing = byID[id] {
                    existing.percent += percent
                    existing.processCount += 1
                    existing.pid = nil
                    byID[id] = existing
                } else {
                    byID[id] = CPUConsumer(id: id, name: process.name, kind: .process, pid: process.pid, processCount: 1, percent: percent)
                }
            }
        }

        var result = byID.values.filter { $0.percent > 0 }
        if let machinePercent, machinePercent - attributed > 0 {
            result.append(CPUConsumer(
                id: CPUConsumer.unattributedID, name: CPUConsumer.unattributedName, kind: .unattributed,
                pid: nil, processCount: 0, percent: machinePercent - attributed
            ))
        }
        result.sort {
            if $0.percent != $1.percent { return $0.percent > $1.percent }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }
        return result
    }

    /// The scan plus any processes from another source (such as `PSCPUSource`) that the scan
    /// could not see. Where both have a pid, the scan wins: it is more precise and has the footprint.
    public static func merging(_ scan: [ProcessEntry], with extra: [ProcessEntry]) -> [ProcessEntry] {
        let seen = Set(scan.map(\.pid))
        return scan + extra.filter { !seen.contains($0.pid) }
    }
}

// MARK: - History

/// A rolling record of who used the CPU, one sample per `append`, holding at most `capacity` samples.
///
/// Each sample keeps only its top consumers, so a consumer outside the top on some sample counts
/// as 0 there. Consumer ids and names are stored once and dropped when no sample refers to them,
/// so memory stays fixed however long it runs.
public struct CPUHistory: Sendable {
    public struct Point: Sendable, Equatable {
        public var id: String
        public var name: String
        public var kind: CPUConsumer.Kind
        public var percent: Double

        public var isApp: Bool { kind == .app }
    }

    public struct Sample: Sendable, Equatable {
        public var date: Date
        /// The whole machine, in percent of one core.
        public var totalPercent: Double
        /// The top consumers of this sample, biggest first.
        public var consumers: [Point]
    }

    public struct Average: Sendable, Equatable {
        public var id: String
        public var name: String
        public var kind: CPUConsumer.Kind
        /// From the most recent sample that listed it.
        public var pid: pid_t?
        /// Average percent of one core over the window, counting samples where it was absent as 0.
        public var percent: Double

        public var isApp: Bool { kind == .app }
    }

    public struct SeriesPoint: Sendable, Equatable {
        public var date: Date
        public var percent: Double
    }

    private struct Slot: Sendable {
        var key: UInt32
        var percent: Float
    }

    private struct Stored: Sendable {
        var date: Date
        var totalPercent: Float
        var slots: ContiguousArray<Slot>
    }

    private struct Info: Sendable {
        var id: String
        var name: String
        var kind: CPUConsumer.Kind
        var pid: pid_t?
        var references: Int
    }

    public let capacity: Int
    public let topCount: Int

    private var ring: ContiguousArray<Stored> = []
    private var head = 0  // index of the oldest sample once the ring is full
    private var keys: [String: UInt32] = [:]
    private var infos: [UInt32: Info] = [:]
    private var nextKey: UInt32 = 0

    /// - Parameters:
    ///   - capacity: samples kept; 300 is 30 minutes at one sample every 6 seconds.
    ///   - topCount: consumers kept per sample.
    public init(capacity: Int, topCount: Int = 10) {
        self.capacity = max(1, capacity)
        self.topCount = max(0, topCount)
        ring.reserveCapacity(self.capacity)
    }

    public var count: Int { ring.count }

    /// Adds one sample, dropping the oldest when full.
    ///
    /// - Parameters:
    ///   - totalPercent: the whole machine in percent of one core (`ProcessCPU.machinePercent(from:)`).
    ///   - consumers: from `ProcessCPU.consumers`; only the biggest `topCount` are kept.
    public mutating func append(date: Date, totalPercent: Double, consumers: [CPUConsumer]) {
        let top = consumers.lazy.filter { $0.percent > 0 }.sorted { $0.percent > $1.percent }.prefix(topCount)
        var slots = ContiguousArray<Slot>()
        slots.reserveCapacity(top.count)
        var used: Set<UInt32> = []
        for consumer in top {
            let key = intern(consumer)
            // The same id twice in one sample is added together rather than referenced twice.
            if used.insert(key).inserted {
                slots.append(Slot(key: key, percent: Float(consumer.percent)))
            } else if let index = slots.firstIndex(where: { $0.key == key }) {
                slots[index].percent += Float(consumer.percent)
                release(key)
            }
        }
        let stored = Stored(date: date, totalPercent: Float(max(0, totalPercent)), slots: slots)
        if ring.count < capacity {
            ring.append(stored)
        } else {
            for slot in ring[head].slots { release(slot.key) }
            ring[head] = stored
            head = (head + 1) % capacity
        }
    }

    /// Every sample, oldest first.
    public var samples: [Sample] {
        ordered.map { stored in
            Sample(
                date: stored.date,
                totalPercent: Double(stored.totalPercent),
                consumers: stored.slots.compactMap { slot in
                    infos[slot.key].map { Point(id: $0.id, name: $0.name, kind: $0.kind, percent: Double(slot.percent)) }
                }
            )
        }
    }

    /// Consumers ranked by their average over the last `seconds` before the newest sample, biggest first.
    public func ranking(over seconds: TimeInterval) -> [Average] {
        let window = samples(within: seconds)
        guard !window.isEmpty else { return [] }
        var sums: [UInt32: Double] = [:]
        for stored in window {
            for slot in stored.slots { sums[slot.key, default: 0] += Double(slot.percent) }
        }
        let divisor = Double(window.count)
        return sums.compactMap { key, sum -> Average? in
            guard let info = infos[key] else { return nil }
            return Average(id: info.id, name: info.name, kind: info.kind, pid: info.pid, percent: sum / divisor)
        }
        .sorted {
            if $0.percent != $1.percent { return $0.percent > $1.percent }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }
    }

    /// One consumer over time: a point per sample, oldest first, 0 where it was absent.
    /// With `seconds`, only the samples within that long before the newest one.
    public func series(for id: String, over seconds: TimeInterval? = nil) -> [SeriesPoint] {
        let window = seconds.map { samples(within: $0) } ?? Array(ordered)
        let key = keys[id]
        return window.map { stored in
            let percent = key.flatMap { key in stored.slots.first { $0.key == key }?.percent } ?? 0
            return SeriesPoint(date: stored.date, percent: Double(percent))
        }
    }

    // MARK: Private

    private var ordered: [Stored] {
        guard ring.count == capacity, head > 0 else { return Array(ring) }
        return Array(ring[head...]) + Array(ring[..<head])
    }

    private func samples(within seconds: TimeInterval) -> [Stored] {
        let all = ordered
        guard let newest = all.last?.date else { return [] }
        let start = newest.addingTimeInterval(-max(0, seconds))
        return all.filter { $0.date >= start && $0.date <= newest }
    }

    private mutating func intern(_ consumer: CPUConsumer) -> UInt32 {
        if let key = keys[consumer.id], var info = infos[key] {
            info.name = consumer.name
            info.kind = consumer.kind
            info.pid = consumer.pid
            info.references += 1
            infos[key] = info
            return key
        }
        let key = nextKey
        nextKey &+= 1
        keys[consumer.id] = key
        infos[key] = Info(id: consumer.id, name: consumer.name, kind: consumer.kind, pid: consumer.pid, references: 1)
        return key
    }

    private mutating func release(_ key: UInt32) {
        guard var info = infos[key] else { return }
        info.references -= 1
        if info.references <= 0 {
            infos[key] = nil
            keys[info.id] = nil
        } else {
            infos[key] = info
        }
    }
}

// MARK: - Optional source for processes the scan cannot see

/// Reads every process's CPU time by running `/bin/ps`, which is setuid root and so can see the
/// processes of other users (WindowServer and other system daemons) that `ProcessScanner.scan()`
/// cannot. Opt-in only: it starts a process each time, so use it while a details view is open,
/// never as part of the always-on sampling loop.
///
/// The entries it returns have a footprint of 0 because `ps` does not report one: use them for CPU,
/// never for memory decisions. Merge them with a scan through `ProcessCPU.merging`.
public enum PSCPUSource {
    public static let executable = "/bin/ps"
    public static let arguments = ["-A", "-o", "pid=,ppid=,time=,comm="]

    /// Runs `ps` and parses its output. Nil if it cannot start, fails, or takes longer than `timeout`.
    public static func read(timeout: TimeInterval = 2) -> [ProcessEntry]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["LC_ALL": "C"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }

        // Read while it runs so a full pipe cannot stall it.
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box()
        let readDone = DispatchSemaphore(value: 0)
        let handle = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            box.data = handle.readDataToEndOfFile()
            readDone.signal()
        }

        let deadline = DispatchTime.now() + timeout
        guard finished.wait(timeout: deadline) == .success else {
            process.terminate()
            _ = finished.wait(timeout: .now() + 0.5)
            _ = readDone.wait(timeout: .now() + 0.5)
            return nil
        }
        guard readDone.wait(timeout: .now() + 0.5) == .success,
              process.terminationStatus == 0,
              let text = String(data: box.data, encoding: .utf8) else { return nil }
        return parse(text)
    }

    /// Parses lines of `pid ppid time comm`. Lines that do not parse are skipped, never guessed at.
    public static func parse(_ text: String) -> [ProcessEntry] {
        var result: [ProcessEntry] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4,
                  let pid = pid_t(fields[0]), pid >= 0,
                  let ppid = pid_t(fields[1]),
                  let time = parseTime(fields[2]) else { continue }
            let command = fields[3].trimmingCharacters(in: .whitespaces)
            guard !command.isEmpty else { continue }
            // `comm` is the executable's path for most processes; keep the last component as the name.
            let name = command.split(separator: "/").last.map(String.init) ?? command
            result.append(ProcessEntry(pid: pid, ppid: ppid, responsiblePid: 0, footprint: 0, name: name, cpuTime: time))
        }
        return result
    }

    /// "[[dd-]hh:]mm:ss.cc" to nanoseconds.
    static func parseTime<S: StringProtocol>(_ text: S) -> UInt64? {
        var rest = Substring(text)
        var days: UInt64 = 0
        if let dash = rest.firstIndex(of: "-") {
            guard let value = UInt64(rest[..<dash]) else { return nil }
            days = value
            rest = rest[rest.index(after: dash)...]
        }
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        let secondsPart = parts[parts.count - 1]
        let pieces = secondsPart.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(pieces.count), let seconds = UInt64(pieces[0]) else { return nil }
        var fraction: UInt64 = 0
        if pieces.count == 2 {
            let digits = pieces[1]
            guard !digits.isEmpty, digits.count <= 9, let value = UInt64(digits) else { return nil }
            fraction = value
            for _ in digits.count..<9 { fraction *= 10 }
        }
        guard let minutes = UInt64(parts[parts.count - 2]) else { return nil }
        var hours: UInt64 = 0
        if parts.count == 3 {
            guard let value = UInt64(parts[0]) else { return nil }
            hours = value
        }
        let totalSeconds = ((days * 24 + hours) * 60 + minutes) * 60 + seconds
        return totalSeconds * 1_000_000_000 + fraction
    }
}
