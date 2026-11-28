import AppKit
import SwiftUI
import WamCore

/// The sections of the details window, each reached from a card in the popover.
enum DetailSection: Int, CaseIterable {
    case cpu
    case storage
    case heat

    /// "cpu", "storage" or "heat", as typed after `--open-details`.
    init?(name: String) {
        switch name.lowercased() {
        case "cpu": self = .cpu
        case "storage": self = .storage
        case "heat": self = .heat
        default: return nil
        }
    }
}

/// The window behind the popover: the same readings, with room for history and lists.
/// Created when opened and dropped when closed, like the popover and Settings.
struct DetailsView: View {
    static let size = CGSize(width: 720, height: 660)

    @ObservedObject var monitor: Monitor
    @ObservedObject var store: SettingsStore
    @ObservedObject var log: ActivityLog
    @Local var section: DetailSection
    /// Kept here, not in the Storage tab, so a look at what can be cleaned survives a change of tab.
    @Local private var cleaner: CleanerModel

    /// - Parameter cleaner: preview rendering passes one that looks in a made-up folder.
    init(monitor: Monitor, store: SettingsStore, log: ActivityLog, section: DetailSection, cleaner: CleanerModel? = nil) {
        self.monitor = monitor
        self.store = store
        self.log = log
        _section = Local(wrappedValue: section)
        _cleaner = Local(wrappedValue: cleaner ?? CleanerModel())
    }

    var body: some View {
        TabView(selection: $section) {
            CPUDetail(snapshot: monitor.snapshot, log: log)
                .tabItem { Label("CPU", systemImage: "cpu") }
                .tag(DetailSection.cpu)
            StorageDetail(snapshot: monitor.snapshot, cleaner: cleaner)
                .tabItem { Label("Storage", systemImage: "internaldrive") }
                .tag(DetailSection.storage)
            HeatDetail(snapshot: monitor.snapshot, store: store)
                .tabItem { Label("Heat", systemImage: "thermometer.medium") }
                .tag(DetailSection.heat)
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }
}

// MARK: - Shared pieces

/// A heading inside a details card, optionally with something at the trailing edge.
struct DetailHeading<Trailing: View>: View {
    var title: String
    var trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Spacer()
            trailing
        }
    }
}

extension DetailHeading where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

/// Small grey text under a chart or list that says how to read it.
struct DetailNote: View {
    var text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// How far back a chart looks.
struct WindowPicker: View {
    @Binding var window: TimeInterval

    var body: some View {
        Picker("Show the last", selection: $window) {
            Text("5 min").tag(TimeInterval(300))
            Text("15 min").tag(TimeInterval(900))
            Text("30 min").tag(TimeInterval(1800))
            Text("1 hour").tag(TimeInterval(3600))
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
    }
}

// MARK: - CPU

private struct CPUDetail: View {
    var snapshot: Snapshot
    var log: ActivityLog
    @Local private var window: TimeInterval = 900

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                history
                rightNow
            }
            .padding(16)
        }
    }

    private var header: some View {
        let cpu = snapshot.cpu
        return Card {
            HStack(alignment: .bottom, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(Int((cpu.total * 100).rounded()))%")
                        .font(.system(size: 30, weight: .semibold).monospacedDigit())
                    Text("user \(Int((cpu.user * 100).rounded()))% · system \(Int((cpu.system * 100).rounded()))% · \(cpu.perCore.count) cores")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Sparkline(values: snapshot.cpuHistory, color: Palette.app)
                    .frame(width: 220, height: 44)
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(Array(cpu.perCore.enumerated()), id: \.offset) { _, load in
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.1))
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Palette.app)
                                .frame(height: max(2, 44 * CGFloat(min(1, load))))
                        }
                        .frame(width: 8, height: 44)
                    }
                }
                .accessibilityLabel("Load per core")
            }
        }
    }

    private var history: some View {
        Card {
            DetailHeading("Who used the CPU") { WindowPicker(window: $window) }
            if let timeline = snapshot.cpuTimeline, timeline.count > 1 {
                let chart = chart(from: timeline)
                TimeChart(
                    dates: chart.dates, series: chart.series, window: window, end: chart.dates.last ?? Date(),
                    stacked: true, label: { "\(Int($0.rounded()))%" }
                )
                .frame(height: 190)
                ChartLegend(items: chart.legend)
                DetailNote("Share of the whole Mac's CPU. The key shows each one's average over the time shown; what the app could not name is under \(CPUConsumer.unattributedName).")
            } else {
                Text("Collecting. The chart fills in as the app runs, one reading every six seconds.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
    }

    private var rightNow: some View {
        Card {
            DetailHeading("Using the CPU right now")
            let users = Array(snapshot.cpuUsers.prefix(12))
            let largest = max(1, users.first?.consumer.percent ?? 1)
            if users.isEmpty {
                Text("Reading processes…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 1) {
                ForEach(users) { user in
                    let consumer = user.consumer
                    ClosableRow(
                        pid: consumer.pid ?? 0,
                        name: consumer.name,
                        bundleID: user.bundleID,
                        icon: consumer.isApp ? IconCache.icon(bundleID: user.bundleID, pid: consumer.pid) : nil,
                        caption: consumer.processCount > 1 ? "\(consumer.processCount) processes" : nil,
                        tag: nil,
                        footprint: user.footprint,
                        value: Self.percent(consumer.percent),
                        isProtected: user.isProtected,
                        canQuit: user.canQuit,
                        share: consumer.percent / largest,
                        log: log,
                        origin: "the details window"
                    )
                }
            }
            DetailNote("100% is one core fully busy, the way Activity Monitor counts, so a busy app can show more than 100%. Each app includes its helper processes.")
        }
    }

    private struct Chart {
        var dates: [Date]
        var series: [ChartSeries]
        var legend: [(id: String, name: String, color: Color, value: String)]
    }

    /// The five biggest users over the window as layers, with everything else as a grey layer on top.
    private func chart(from timeline: CPUHistory) -> Chart {
        let all = timeline.samples
        guard let newest = all.last?.date else { return Chart(dates: [], series: [], legend: []) }
        let samples = all.filter { $0.date >= newest.addingTimeInterval(-window) }
        let scale = 1 / Double(max(1, snapshot.cpu.perCore.count))
        let top = Array(timeline.ranking(over: window).filter { $0.percent > 0 }.prefix(Palette.series.count))

        var series: [ChartSeries] = []
        var legend: [(id: String, name: String, color: Color, value: String)] = []
        var named = [Double](repeating: 0, count: samples.count)
        for (index, average) in top.enumerated() {
            let values = samples.map { sample in (sample.consumers.first { $0.id == average.id }?.percent ?? 0) * scale }
            for (position, value) in values.enumerated() { named[position] += value }
            let color = average.kind == .unattributed ? Palette.cached : Palette.series[index]
            series.append(ChartSeries(id: average.id, name: average.name, color: color, values: values))
            legend.append((average.id, average.name, color, Self.share(average.percent * scale)))
        }
        let rest = samples.enumerated().map { position, sample in max(0, sample.totalPercent * scale - named[position]) }
        if rest.contains(where: { $0 >= 0.5 }) {
            series.append(ChartSeries(id: "rest", name: "Everything else", color: Palette.free, values: rest))
            legend.append(("rest", "Everything else", Palette.free, Self.share(rest.reduce(0, +) / Double(max(1, rest.count)))))
        }
        return Chart(dates: samples.map(\.date), series: series, legend: legend)
    }

    private static func percent(_ value: Double) -> String {
        value < 9.95 ? String(format: "%.1f%%", value) : "\(Int(value.rounded()))%"
    }

    private static func share(_ value: Double) -> String {
        value < 9.95 ? String(format: "%.1f%%", value) : "\(Int(value.rounded()))%"
    }
}

// MARK: - Storage

private struct StorageDetail: View {
    var snapshot: Snapshot
    var cleaner: CleanerModel
    @Local private var window: TimeInterval = 900

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                space
                speed
                swap
                CleanerCard(model: cleaner)
            }
            .padding(16)
        }
    }

    private var space: some View {
        Card {
            DetailHeading("Space")
            if snapshot.volumes.isEmpty {
                Text("Reading the disks…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            ForEach(snapshot.volumes) { volume in
                VolumeRow(volume: volume)
            }
        }
    }

    private var speed: some View {
        Card {
            DetailHeading("Disk speed") { WindowPicker(window: $window) }
            HStack(spacing: 28) {
                SpeedFigure(title: "Reading", value: snapshot.disk?.readPerSecond, color: Palette.series[0])
                SpeedFigure(title: "Writing", value: snapshot.disk?.writePerSecond, color: Palette.series[1])
                Spacer()
            }
            if let points = snapshot.diskTimeline, points.count > 1 {
                TimeChart(
                    dates: points.map(\.date),
                    series: [
                        ChartSeries(id: "read", name: "Reading", color: Palette.series[0], values: points.map { $0.read }),
                        ChartSeries(id: "write", name: "Writing", color: Palette.series[1], values: points.map { $0.write }),
                    ],
                    window: window, end: points.last?.date ?? Date(),
                    label: { DiskFormat.speed($0) }, leftInset: 66
                )
                .frame(height: 150)
            }
            if let disk = snapshot.disk {
                DetailNote("Since the Mac started: \(DiskFormat.size(disk.totalRead)) read and \(DiskFormat.size(disk.totalWritten)) written, across \(disk.driveCount) \(disk.driveCount == 1 ? "drive" : "drives").")
            } else {
                DetailNote("This Mac does not report disk activity to apps.")
            }
        }
    }

    private var swap: some View {
        let memory = snapshot.memory
        let used = snapshot.swap?.usedBytes ?? memory.swapUsed
        let allocated = snapshot.swap?.allocatedBytes ?? memory.swapTotal
        return Card {
            DetailHeading("Swap")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(ByteFormat.string(used))
                    .font(.system(size: 22, weight: .semibold).monospacedDigit())
                Text(allocated > 0 ? "in use, of \(ByteFormat.string(allocated)) set aside" : "in use")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if allocated > 0 {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Palette.free)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Palette.compressed)
                            .frame(width: max(3, geometry.size.width * CGFloat(min(1, Double(used) / Double(allocated)))))
                    }
                }
                .frame(height: 6)
                .accessibilityHidden(true)
            }
            let facts = swapFacts(memory: memory)
            if !facts.isEmpty {
                Text(facts.joined(separator: " · "))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DetailNote("Swap is disk space macOS borrows as extra memory once real memory is full. A little is normal. A lot that keeps growing means the Mac is short of memory, and everything that lands in swap is slower to get back.")
        }
    }

    private func swapFacts(memory: MemorySample) -> [String] {
        var facts: [String] = []
        if let count = snapshot.swap?.fileCount, count > 0, let onDisk = snapshot.swap?.bytesOnDisk {
            facts.append("\(count) swap \(count == 1 ? "file takes" : "files take") \(DiskFormat.size(onDisk)) of the startup disk")
        }
        if snapshot.swap?.isEncrypted == true { facts.append("encrypted") }
        if memory.compressed > 0 {
            facts.append("\(ByteFormat.string(memory.compressed)) of memory is squeezed smaller before any of it is swapped")
        }
        return facts
    }
}

/// One drive: its name, how much is available, and a bar of used, clearable and free space.
private struct VolumeRow: View {
    var volume: DiskVolume

    /// 0 fine, 1 getting full, 2 nearly full.
    private var severity: Int {
        guard let available = volume.availableBytes, let total = volume.totalBytes, total > 0 else { return 0 }
        let share = Double(available) / Double(total)
        if share < 0.05 || available < 5_000_000_000 { return 2 }
        return share < 0.10 || available < 15_000_000_000 ? 1 : 0
    }

    var body: some View {
        let color = severity == 0 ? Palette.app : Palette.severity(severity)
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: volume.isStartup || volume.isInternal == true ? "internaldrive" : "externaldrive")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(volume.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer()
                if let available = volume.availableBytes, let total = volume.totalBytes {
                    Text("\(DiskFormat.size(available)) available of \(DiskFormat.size(total))")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(severity == 0 ? Color.secondary : color)
                }
            }
            if let total = volume.totalBytes, total > 0 {
                let used = Double(volume.usedBytes ?? 0) / Double(total)
                let clearable = Double(volume.purgeableBytes ?? 0) / Double(total)
                GeometryReader { geometry in
                    HStack(spacing: 1.5) {
                        Rectangle().fill(color).frame(width: max(0, geometry.size.width * CGFloat(used) - 1.5))
                        if clearable > 0.002 {
                            Rectangle().fill(color.opacity(0.38)).frame(width: max(0, geometry.size.width * CGFloat(clearable) - 1.5))
                        }
                        Rectangle().fill(Palette.free)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .frame(height: 10)
                .accessibilityHidden(true)
            }
            if let clearable = volume.purgeableBytes, clearable > 500_000_000, let free = volume.freeBytes {
                DetailNote("\(DiskFormat.size(free)) is empty right now. The other \(DiskFormat.size(clearable)) of the available space (the paler part) holds files macOS clears by itself when room is needed.")
            }
        }
        .padding(.vertical, 2)
    }
}

private struct SpeedFigure: View {
    var title: String
    var value: Double?
    var color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
                Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(value.map(DiskFormat.speed) ?? "–")
                .font(.system(size: 20, weight: .semibold).monospacedDigit())
        }
    }
}

// MARK: - Heat

/// Temperatures in the unit chosen in Settings: Celsius unless switched.
struct Heat {
    var unit: TemperatureUnit

    init(_ settings: WamSettings) { unit = settings.temperatureUnit }
    init(unit: TemperatureUnit) { self.unit = unit }

    func degrees(_ celsius: Double) -> Double {
        unit == .fahrenheit ? celsius * 9 / 5 + 32 : celsius
    }

    /// "62°"
    func string(_ celsius: Double) -> String {
        "\(Int(degrees(celsius).rounded()))°"
    }

    /// A scale for a temperature chart whose four steps land on round numbers in either unit.
    func scale(hottestCelsius: Double) -> (floor: Double, top: Double) {
        let hottest = degrees(hottestCelsius)
        if unit == .fahrenheit { return (60, hottest <= 220 ? 220 : 260) }
        return (20, hottest <= 100 ? 100 : 140)
    }

    static func color(_ level: ThrottleLevel) -> Color {
        switch level {
        case .none: return Color(nsColor: .systemGreen)
        case .light, .moderate: return Color(nsColor: .systemOrange)
        case .heavy, .critical: return Color(nsColor: .systemRed)
        }
    }
}

private struct HeatDetail: View {
    var snapshot: Snapshot
    @ObservedObject var store: SettingsStore
    @Local private var window: TimeInterval = 900
    @Local private var showingSensors = false

    private var heat: Heat { Heat(store.settings) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                status
                history
                onset
                sensorList
            }
            .padding(16)
        }
    }

    // MARK: Now

    private var status: some View {
        let level = snapshot.throttle?.level ?? .none
        return Card {
            HStack(spacing: 8) {
                Circle().fill(Heat.color(level)).frame(width: 10, height: 10)
                Text(snapshot.throttle?.label ?? "Throttling is not reported on this Mac")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                if let limit = snapshot.throttle?.speedLimitPercent, limit < 100 {
                    Text("CPU held to \(limit)% of full speed")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Picker("Temperature in", selection: $store.settings.temperatureUnit) {
                    ForEach(TemperatureUnit.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            Text(statusNote(level))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let temperatures = snapshot.temperatures {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(tiles(temperatures), id: \.title) { tile in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                RoundedRectangle(cornerRadius: 2).fill(tile.color).frame(width: 8, height: 8)
                                Text(tile.title).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Text(heat.string(tile.celsius))
                                .font(.system(size: 24, weight: .semibold).monospacedDigit())
                            Text(tile.note ?? " ")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 4)
            } else {
                DetailNote("This Mac does not report its temperatures to apps.")
            }
        }
    }

    private func statusNote(_ level: ThrottleLevel) -> String {
        guard snapshot.throttle != nil else { return "" }
        if level == .none {
            return "macOS is not slowing the Mac down for heat. When it gets hot enough, macOS holds the processor back to cool it, and that shows here."
        }
        return "macOS is holding the processor back to cool the Mac, so things run slower than usual. It carries on for a minute or so after the heat has dropped."
    }

    private struct Tile {
        var title: String
        var celsius: Double
        var color: Color
        var note: String?
    }

    /// What each line on the chart is, in the same order and colours as the chart.
    private func tiles(_ temperatures: TemperatureHeadlines) -> [Tile] {
        var tiles: [Tile] = []
        if let cpu = temperatures.cpuDetail {
            tiles.append(Tile(title: "CPU", celsius: cpu.hottest, color: Palette.series[1], note: cpu.sensorCount > 1 ? "hottest spot, average \(heat.string(cpu.average))" : nil))
        }
        if let gpu = temperatures.gpu { tiles.append(Tile(title: "Graphics", celsius: gpu, color: Palette.series[3])) }
        if let enclosure = temperatures.enclosure { tiles.append(Tile(title: "Case", celsius: enclosure, color: Palette.series[0], note: "where your palms rest")) }
        if let battery = temperatures.battery { tiles.append(Tile(title: "Battery", celsius: battery, color: Palette.series[2])) }
        if let ssd = temperatures.ssd { tiles.append(Tile(title: "Storage", celsius: ssd, color: Palette.series[4])) }
        return tiles
    }

    // MARK: Over time

    private var history: some View {
        Card {
            DetailHeading("Temperature over time") { WindowPicker(window: $window) }
            if let timeline = snapshot.heatTimeline, timeline.count > 1 {
                let points = timeline.points
                let lines: [(id: String, name: String, color: Color, value: (TemperatureHistoryPoint) -> Double?)] = [
                    ("cpu", "CPU", Palette.series[1], { $0.cpu }),
                    ("gpu", "Graphics", Palette.series[3], { $0.gpu }),
                    ("case", "Case", Palette.series[0], { $0.enclosure }),
                    ("battery", "Battery", Palette.series[2], { $0.battery }),
                    ("ssd", "Storage", Palette.series[4], { $0.ssd }),
                ]
                let series = lines.compactMap { line -> ChartSeries? in
                    let values = points.map { line.value($0).map(heat.degrees) }
                    return values.contains(where: { $0 != nil }) ? ChartSeries(id: line.id, name: line.name, color: line.color, values: values) : nil
                }
                let hottest = points.reduce(0.0) { max($0, $1.cpu ?? 0, $1.gpu ?? 0, $1.ssd ?? 0, $1.battery ?? 0, $1.enclosure ?? 0) }
                let scale = heat.scale(hottestCelsius: hottest)
                TimeChart(
                    dates: points.map(\.date), series: series, window: window, end: points.last?.date ?? Date(),
                    bands: Self.bands(points), floor: scale.floor, top: scale.top, label: { "\(Int($0.rounded()))°" }
                )
                .frame(height: 190)
                DetailNote("In \(heat.unit.label). Shaded stretches are when macOS was holding the Mac back: orange for throttled, red for heavily throttled.")
            } else {
                Text(snapshot.temperatures == nil
                    ? "There are no temperatures to chart on this Mac."
                    : "Collecting. The chart fills in as the app runs, one reading every six seconds.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 100)
            }
        }
    }

    /// Runs of throttled readings, as stretches to shade.
    private static func bands(_ points: [TemperatureHistoryPoint]) -> [ChartBand] {
        var bands: [ChartBand] = []
        var start: Date?
        var worst = ThrottleLevel.none
        for point in points {
            if point.level > .none {
                if start == nil { start = point.date }
                worst = max(worst, point.level)
            } else if let began = start {
                bands.append(ChartBand(start: began, end: point.date, color: Heat.color(worst)))
                start = nil
                worst = .none
            }
        }
        if let began = start { bands.append(ChartBand(start: began, end: nil, color: Heat.color(worst))) }
        return bands
    }

    // MARK: When throttling starts

    private var onset: some View {
        Card {
            DetailHeading("When throttling starts")
            if let summary = snapshot.throttleOnset {
                Text(summary.count == 1
                    ? "The one time it has been seen, throttling began with the hottest part of the CPU at \(heat.string(summary.median))."
                    : "On this Mac, throttling has begun with the hottest part of the CPU at around \(heat.string(summary.median)) (\(summary.count) times, between \(heat.string(summary.lowest)) and \(heat.string(summary.highest))).")
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No throttling has been seen yet. When it happens, the app notes how hot the CPU, the case and the battery were at that moment, and over time this shows the temperature at which this Mac starts to slow down.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let recent = Array(snapshot.throttleEpisodes.suffix(5).reversed())
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(recent) { episode in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(Heat.color(episode.highestLevel)).frame(width: 7, height: 7)
                            Text(Self.when(episode))
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .frame(width: 176, alignment: .leading)
                            Text(readings(episode))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    /// "Today 14:32, 4 min" or "28 Nov 09:10, still going".
    private static func when(_ episode: ThrottleEpisode) -> String {
        let day = Calendar.current.isDateInToday(episode.start)
            ? "Today " + episode.start.formatted(date: .omitted, time: .shortened)
            : episode.start.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        guard let end = episode.end else { return day + ", still going" }
        let seconds = end.timeIntervalSince(episode.start)
        return day + ", " + (seconds < 90 ? "\(Int(seconds.rounded())) s" : "\(Int((seconds / 60).rounded())) min")
    }

    private func readings(_ episode: ThrottleEpisode) -> String {
        var parts: [String] = [episode.highestLevel.label.lowercased()]
        var began: [String] = []
        if let cpu = episode.atStart.cpu { began.append("CPU \(heat.string(cpu))") }
        if let enclosure = episode.atStart.enclosure { began.append("case \(heat.string(enclosure))") }
        if let battery = episode.atStart.battery { began.append("battery \(heat.string(battery))") }
        if !began.isEmpty { parts.append("began at " + began.joined(separator: ", ")) }
        if let peak = episode.peak.cpu { parts.append("peaked at \(heat.string(peak))") }
        return parts.joined(separator: " · ")
    }

    // MARK: Every sensor

    private var sensorList: some View {
        Card {
            DetailHeading("Every sensor") {
                Button(showingSensors ? "Hide" : "Show \(snapshot.sensors.isEmpty ? "" : "all \(snapshot.sensors.count)")") {
                    showingSensors.toggle()
                }
                .controlSize(.small)
                .disabled(snapshot.sensors.isEmpty)
            }
            if showingSensors {
                let sensors = snapshot.sensors.sorted {
                    $0.role.rawValue != $1.role.rawValue ? Self.order($0.role) < Self.order($1.role) : $0.name < $1.name
                }
                let columns = [GridItem(.flexible(), spacing: 18), GridItem(.flexible(), spacing: 18), GridItem(.flexible())]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 3) {
                    ForEach(Array(sensors.enumerated()), id: \.offset) { _, sensor in
                        HStack(spacing: 4) {
                            Text(sensor.name)
                                .font(.system(size: 10))
                                .foregroundStyle(sensor.role == .other ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 2)
                            Text(heat.string(sensor.celsius))
                                .font(.system(size: 10, weight: .medium).monospacedDigit())
                        }
                    }
                }
                DetailNote("Names are the Mac's own. The dimmer ones are sensors whose names do not say what they measure, so they are listed but not used for the figures above.")
            } else {
                DetailNote("The figures above each come from the hottest sensor of its kind. This lists every sensor the Mac reports, by its own name.")
            }
        }
    }

    private static func order(_ role: TemperatureRole) -> Int {
        TemperatureRole.allCases.firstIndex(of: role) ?? TemperatureRole.allCases.count
    }
}

// MARK: - Popover

/// The popover's way into Storage and Heat, which have no card of their own there: one line each.
struct MoreCard: View {
    var snapshot: Snapshot
    var heat: Heat
    var showCPUShortcut: Bool
    var open: (DetailSection) -> Void

    var body: some View {
        let storage = storageLine
        let heat = heatLine
        if showCPUShortcut || storage != nil || heat != nil {
            VStack(spacing: 4) {
                if showCPUShortcut {
                    MoreRow(symbol: "cpu", title: "CPU users", detail: nil, tint: nil) { open(.cpu) }
                }
                if let storage {
                    MoreRow(symbol: "internaldrive", title: "Storage", detail: storage.text, tint: storage.tint) { open(.storage) }
                }
                if let heat {
                    MoreRow(symbol: "thermometer.medium", title: "Heat", detail: heat.text, tint: heat.tint) { open(.heat) }
                }
            }
        }
    }

    private var storageLine: (text: String, tint: Color?)? {
        guard let disk = snapshot.volumes.first(where: \.isStartup) ?? snapshot.volumes.first, let available = disk.availableBytes else { return nil }
        var parts = ["\(DiskFormat.size(available)) available"]
        if let read = snapshot.disk?.readPerSecond, let write = snapshot.disk?.writePerSecond {
            parts.append("↓ \(DiskFormat.speed(read))  ↑ \(DiskFormat.speed(write))")
        }
        let low = available < 5_000_000_000 ? Color(nsColor: .systemRed) : available < 15_000_000_000 ? Color(nsColor: .systemOrange) : nil
        return (parts.joined(separator: " · "), low)
    }

    private var heatLine: (text: String, tint: Color?)? {
        var parts: [String] = []
        if let cpu = snapshot.temperatures?.cpu { parts.append("CPU \(heat.string(cpu))") }
        if let enclosure = snapshot.temperatures?.enclosure { parts.append("case \(heat.string(enclosure))") }
        if let throttle = snapshot.throttle { parts.append(throttle.label.lowercased()) }
        guard !parts.isEmpty else { return nil }
        let level = snapshot.throttle?.level ?? .none
        return (parts.joined(separator: " · "), level == .none ? nil : Heat.color(level))
    }
}

private struct MoreRow: View {
    var symbol: String
    var title: String
    var detail: String?
    /// Set when the line is a warning: low space, or throttling.
    var tint: Color?
    var action: () -> Void
    @Local private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Spacer(minLength: 6)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(tint ?? Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(hovering ? 0.09 : 0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Show details")
    }
}
