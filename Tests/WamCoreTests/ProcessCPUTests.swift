import Foundation
import Testing
@testable import WamCore

private let second: UInt64 = 1_000_000_000
private let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

private func entry(_ pid: pid_t, _ name: String, ppid: pid_t = 1, responsible: pid_t = 0, cpu: UInt64 = 0) -> ProcessEntry {
    ProcessEntry(pid: pid, ppid: ppid, responsiblePid: responsible == 0 ? pid : responsible, footprint: 0, name: name, cpuTime: cpu)
}

@Suite struct CPUTimeConversionTests {
    @Test func appleSiliconTimebaseConvertsToNanoseconds() {
        // 125/3: 24 million units are one second.
        #expect(ProcessScanner.nanoseconds(fromAbsolute: 24_000_000, numer: 125, denom: 3) == second)
        #expect(ProcessScanner.nanoseconds(fromAbsolute: 1, numer: 125, denom: 3) == 41)
    }

    @Test func intelTimebaseIsIdentity() {
        #expect(ProcessScanner.nanoseconds(fromAbsolute: 123_456_789, numer: 1, denom: 1) == 123_456_789)
    }

    @Test func largeValuesDoNotOverflow() {
        // A year of CPU time in Apple silicon units.
        let year: UInt64 = 365 * 24 * 3600 * 24_000_000
        #expect(ProcessScanner.nanoseconds(fromAbsolute: year, numer: 125, denom: 3) == 365 * 24 * 3600 * second)
    }

    @Test func existingInitializerDefaultsCPUTimeToZero() {
        #expect(ProcessEntry(pid: 1, ppid: 0, responsiblePid: 0, footprint: 0, name: "x").cpuTime == 0)
    }
}

@Suite struct ProcessCPUTrackerTests {
    @Test func firstUpdateIsZero() {
        var tracker = ProcessCPUTracker()
        let usage = tracker.update(entries: [entry(10, "a", cpu: 5 * second)], at: t0)
        #expect(usage == [10: 0])
    }

    @Test func oneBusyCoreIsOneHundred() {
        var tracker = ProcessCPUTracker()
        _ = tracker.update(entries: [entry(10, "a", cpu: 0), entry(11, "b", cpu: 0)], at: t0)
        let usage = tracker.update(
            entries: [entry(10, "a", cpu: 6 * second), entry(11, "b", cpu: 15 * second)],
            at: t0.addingTimeInterval(6)
        )
        #expect(abs(usage[10]! - 100) < 1e-9)
        #expect(abs(usage[11]! - 250) < 1e-9)
    }

    @Test func newPidStartsAtZero() {
        var tracker = ProcessCPUTracker()
        _ = tracker.update(entries: [entry(10, "a", cpu: 0)], at: t0)
        let usage = tracker.update(entries: [entry(10, "a", cpu: second), entry(12, "c", cpu: 90 * second)], at: t0.addingTimeInterval(2))
        #expect(usage[12] == 0)
        #expect(abs(usage[10]! - 50) < 1e-9)
    }

    @Test func reusedPidIsTreatedAsNew() {
        var tracker = ProcessCPUTracker()
        _ = tracker.update(entries: [entry(10, "old", cpu: 50 * second)], at: t0)
        let reused = tracker.update(entries: [entry(10, "new", cpu: 2 * second)], at: t0.addingTimeInterval(5))
        #expect(reused[10] == 0)
        let next = tracker.update(entries: [entry(10, "new", cpu: 4 * second)], at: t0.addingTimeInterval(7))
        #expect(abs(next[10]! - 100) < 1e-9)
    }

    @Test func goneProcessesAreForgotten() {
        var tracker = ProcessCPUTracker()
        _ = tracker.update(entries: [entry(10, "a", cpu: second)], at: t0)
        let gone = tracker.update(entries: [], at: t0.addingTimeInterval(1))
        #expect(gone.isEmpty)
        // Back with the same pid: there is no baseline any more.
        let back = tracker.update(entries: [entry(10, "a", cpu: 3 * second)], at: t0.addingTimeInterval(2))
        #expect(back[10] == 0)
    }

    @Test func zeroOrNegativeIntervalGivesZero() {
        var tracker = ProcessCPUTracker()
        _ = tracker.update(entries: [entry(10, "a", cpu: 0)], at: t0)
        #expect(tracker.update(entries: [entry(10, "a", cpu: second)], at: t0) == [10: 0])
        #expect(tracker.update(entries: [entry(10, "a", cpu: 2 * second)], at: t0.addingTimeInterval(-5)) == [10: 0])
        // A sane interval afterwards works again.
        let usage = tracker.update(entries: [entry(10, "a", cpu: 3 * second)], at: t0.addingTimeInterval(-4))
        #expect(abs(usage[10]! - 100) < 1e-9)
    }
}

@Suite struct CPUConsumerTests {
    private let processes = [
        entry(100, "Browser"),
        entry(101, "Browser Helper", ppid: 100, responsible: 100),
        entry(102, "WebContent", responsible: 100),
        entry(200, "Chat"),
        entry(300, "node"),
        entry(301, "node"),
        entry(400, "daemon"),
        entry(500, "idle"),
    ]
    private let units: [pid_t: Bool] = [100: true, 200: true]
    private let owners: [pid_t: ProcessOwner] = [
        100: ProcessOwner(name: "Browser", isFrontmost: true),
        200: ProcessOwner(name: "Chat", isFrontmost: false),
    ]
    private let usage: [pid_t: Double] = [100: 10, 101: 20, 102: 30, 200: 5, 300: 40, 301: 15, 400: 7, 500: 0]

    @Test func appsRollUpTheirHelpers() {
        let list = ProcessCPU.consumers(processes: processes, usage: usage, units: units, owners: owners)
        let browser = list.first { $0.id == CPUConsumer.appID(name: "Browser") }
        #expect(browser?.percent == 60)
        #expect(browser?.pid == 100)
        #expect(browser?.processCount == 3)
        #expect(browser?.isApp == true)
    }

    @Test func sameNamedProcessesAreAddedWithoutAPid() {
        let list = ProcessCPU.consumers(processes: processes, usage: usage, units: units, owners: owners)
        let node = list.first { $0.id == CPUConsumer.processID(name: "node") }
        #expect(node?.percent == 55)
        #expect(node?.pid == nil)
        #expect(node?.processCount == 2)
        #expect(node?.isApp == false)
        let daemon = list.first { $0.id == CPUConsumer.processID(name: "daemon") }
        #expect(daemon?.pid == 400)
    }

    @Test func sortedBiggestFirstAndZerosLeftOut() {
        let list = ProcessCPU.consumers(processes: processes, usage: usage, units: units, owners: owners)
        #expect(list.map(\.name) == ["Browser", "node", "daemon", "Chat"])
    }

    @Test func idsSurviveAPidChange() {
        let first = ProcessCPU.consumers(processes: [entry(300, "node")], usage: [300: 5], units: [:], owners: [:])
        let second = ProcessCPU.consumers(processes: [entry(900, "node")], usage: [900: 5], units: [:], owners: [:])
        #expect(first.map(\.id) == second.map(\.id))
        let appBefore = ProcessCPU.consumers(processes: [entry(100, "Browser")], usage: [100: 1], units: [100: true], owners: owners)
        let appAfter = ProcessCPU.consumers(
            processes: [entry(700, "Browser")], usage: [700: 1], units: [700: true],
            owners: [700: ProcessOwner(name: "Browser", isFrontmost: false)]
        )
        #expect(appBefore.map(\.id) == appAfter.map(\.id))
    }

    @Test func remainderCoversWhatTheScanCannotSee() {
        // 127% attributed, 300% machine-wide.
        let list = ProcessCPU.consumers(processes: processes, usage: usage, units: units, owners: owners, machinePercent: 300)
        let other = list.first { $0.kind == .unattributed }
        #expect(other?.id == CPUConsumer.unattributedID)
        #expect(other?.pid == nil)
        #expect(abs((other?.percent ?? 0) - 173) < 1e-9)
        #expect(list.first?.kind == .unattributed)
    }

    @Test func remainderIsNeverNegative() {
        let list = ProcessCPU.consumers(processes: processes, usage: usage, units: units, owners: owners, machinePercent: 50)
        #expect(!list.contains { $0.kind == .unattributed })
        let none = ProcessCPU.consumers(processes: processes, usage: usage, units: units, owners: owners)
        #expect(!none.contains { $0.kind == .unattributed })
    }

    @Test func machinePercentIsPerCore() {
        let sample = CPUSample(total: 0.25, perCore: [0.5, 0.5, 0, 0])
        #expect(ProcessCPU.machinePercent(from: sample) == 100)
        #expect(ProcessCPU.machinePercent(from: CPUSample()) == 0)
    }

    @Test func mergingPrefersTheScan() {
        let scan = [ProcessEntry(pid: 1, ppid: 0, responsiblePid: 0, footprint: 9, name: "mine", cpuTime: 5)]
        let extra = [entry(1, "mine", cpu: 4), entry(2, "WindowServer", cpu: 8)]
        let merged = ProcessCPU.merging(scan, with: extra)
        #expect(merged.count == 2)
        #expect(merged[0].footprint == 9)
        #expect(merged[1].name == "WindowServer")
    }
}

@Suite struct CPUHistoryTests {
    private func consumer(_ name: String, _ percent: Double, app: Bool = false, pid: pid_t? = nil) -> CPUConsumer {
        CPUConsumer(
            id: app ? CPUConsumer.appID(name: name) : CPUConsumer.processID(name: name), name: name,
            kind: app ? .app : .process, pid: pid, processCount: 1, percent: percent
        )
    }

    @Test func keepsAFixedNumberOfSamplesInOrder() {
        var history = CPUHistory(capacity: 3, topCount: 2)
        for step in 0..<5 {
            history.append(date: t0.addingTimeInterval(Double(step) * 6), totalPercent: Double(step), consumers: [consumer("a", 1)])
        }
        #expect(history.count == 3)
        #expect(history.samples.map(\.totalPercent) == [2, 3, 4])
        #expect(history.samples.map(\.date) == [12, 18, 24].map { t0.addingTimeInterval($0) })
    }

    @Test func keepsOnlyTheTopConsumers() {
        var history = CPUHistory(capacity: 2, topCount: 2)
        history.append(date: t0, totalPercent: 100, consumers: [consumer("small", 1), consumer("big", 50), consumer("mid", 10)])
        #expect(history.samples[0].consumers.map(\.name) == ["big", "mid"])
    }

    @Test func rankingAveragesOverTheWindowCountingAbsenceAsZero() {
        var history = CPUHistory(capacity: 10, topCount: 5)
        history.append(date: t0, totalPercent: 0, consumers: [consumer("old", 500)])
        history.append(date: t0.addingTimeInterval(60), totalPercent: 0, consumers: [consumer("a", 30), consumer("b", 10, app: true, pid: 7)])
        history.append(date: t0.addingTimeInterval(66), totalPercent: 0, consumers: [consumer("b", 50, app: true, pid: 8)])
        let ranking = history.ranking(over: 10)
        #expect(ranking.map(\.name) == ["b", "a"])
        #expect(ranking[0].percent == 30)
        #expect(ranking[0].pid == 8)
        #expect(ranking[0].isApp)
        #expect(ranking[1].percent == 15)
        #expect(history.ranking(over: 3600).first?.name == "old")
    }

    @Test func seriesHasZerosWhereAbsent() {
        var history = CPUHistory(capacity: 10)
        history.append(date: t0, totalPercent: 0, consumers: [consumer("a", 10)])
        history.append(date: t0.addingTimeInterval(6), totalPercent: 0, consumers: [consumer("b", 10)])
        history.append(date: t0.addingTimeInterval(12), totalPercent: 0, consumers: [consumer("a", 30)])
        let series = history.series(for: CPUConsumer.processID(name: "a"))
        #expect(series.map(\.percent) == [10, 0, 30])
        #expect(series.map(\.date) == [0, 6, 12].map { t0.addingTimeInterval($0) })
        #expect(history.series(for: "nobody").map(\.percent) == [0, 0, 0])
        #expect(history.series(for: CPUConsumer.processID(name: "a"), over: 6).map(\.percent) == [0, 30])
    }

    @Test func namesAreDroppedWhenTheirSamplesRollOff() {
        var history = CPUHistory(capacity: 2)
        history.append(date: t0, totalPercent: 0, consumers: [consumer("gone", 10)])
        history.append(date: t0.addingTimeInterval(6), totalPercent: 0, consumers: [consumer("x", 1)])
        history.append(date: t0.addingTimeInterval(12), totalPercent: 0, consumers: [consumer("x", 1)])
        #expect(history.ranking(over: 3600).map(\.name) == ["x"])
        #expect(history.series(for: CPUConsumer.processID(name: "gone")).map(\.percent) == [0, 0])
        // Coming back after being dropped works like new.
        history.append(date: t0.addingTimeInterval(18), totalPercent: 0, consumers: [consumer("gone", 4)])
        #expect(history.series(for: CPUConsumer.processID(name: "gone")).map(\.percent) == [0, 4])
    }

    @Test func emptyHistoryAnswersEmpty() {
        let history = CPUHistory(capacity: 5)
        #expect(history.samples.isEmpty)
        #expect(history.ranking(over: 60).isEmpty)
        #expect(history.series(for: "x").isEmpty)
    }
}

@Suite struct PSCPUSourceTests {
    @Test func parsesTimesInEveryFormat() {
        #expect(PSCPUSource.parseTime("0:00.07") == 70_000_000)
        #expect(PSCPUSource.parseTime("2117:03.08") == (2117 * 60 + 3) * second + 80_000_000)
        #expect(PSCPUSource.parseTime("1:02:03.50") == 3723 * second + 500_000_000)
        #expect(PSCPUSource.parseTime("2-01:00:00") == (49 * 3600) * second)
        #expect(PSCPUSource.parseTime("12:34") == (12 * 60 + 34) * second)
        #expect(PSCPUSource.parseTime("abc") == nil)
        #expect(PSCPUSource.parseTime("1:2:3:4") == nil)
        #expect(PSCPUSource.parseTime("1:x.00") == nil)
    }

    @Test func parsesFixtureOutput() {
        let fixture = """
              1     0  25:12.34 /sbin/launchd
            150     1 2117:03.08 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
            612     1   0:20.25 /Applications/Some App.app/Contents/MacOS/Some App Helper
            700   612   0:00.01 kernel helper
            garbage line
            801     1  bad /usr/bin/thing

            """
        let rows = PSCPUSource.parse(fixture)
        #expect(rows.map(\.pid) == [1, 150, 612, 700])
        #expect(rows.map(\.name) == ["launchd", "WindowServer", "Some App Helper", "kernel helper"])
        #expect(rows[1].cpuTime == (2117 * 60 + 3) * second + 80_000_000)
        #expect(rows[3].ppid == 612)
        #expect(rows.allSatisfy { $0.footprint == 0 })
    }

    @Test func emptyOutputGivesNothing() {
        #expect(PSCPUSource.parse("").isEmpty)
    }

    /// The one live check: the scanner reports CPU time for this test process itself.
    @Test func scanReportsOwnCPUTime() {
        var spin = 0.0
        for index in 0..<2_000_000 { spin += sqrt(Double(index)) }
        #expect(spin > 0)
        let me = ProcessScanner.scan().first { $0.pid == getpid() }
        #expect(me != nil)
        #expect((me?.cpuTime ?? 0) > 0)
    }
}
