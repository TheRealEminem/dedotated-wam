import Foundation
import Testing
@testable import WamCore

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
private func temps(_ cpu: Double?, case enclosure: Double? = 35, battery: Double? = 33) -> ThrottleTemperatures {
    ThrottleTemperatures(cpu: cpu, enclosure: enclosure, battery: battery)
}

// MARK: - Sensors and headlines

@Test func hidNamesGetARoleOnlyWhenClear() {
    #expect(TemperatureSensor.role(forHIDName: "pACC MTR Temp Sensor2") == .cpu)
    #expect(TemperatureSensor.role(forHIDName: "eACC MTR Temp Sensor0") == .cpu)
    #expect(TemperatureSensor.role(forHIDName: "GPU MTR Temp Sensor1") == .gpu)
    #expect(TemperatureSensor.role(forHIDName: "SOC MTR Temp Sensor0") == .soc)
    #expect(TemperatureSensor.role(forHIDName: "gas gauge battery") == .battery)
    #expect(TemperatureSensor.role(forHIDName: "NAND CH0 temp") == .ssd)
    // Names that do not say what they measure stay "other".
    for name in ["PMU tdie3", "PMU2 tdev1", "PMU tcal", "als-temp", "ISP MTR Temp Sensor5", "Unnamed sensor"] {
        #expect(TemperatureSensor.role(forHIDName: name) == .other, "\(name)")
    }
}

@Test func smcPrefixesCountOnlyOnAppleSilicon() {
    #expect(SMCKeyCatalog.prefixRole(forKey: "Tp01", appleSilicon: true) == .cpu)
    #expect(SMCKeyCatalog.prefixRole(forKey: "Te05", appleSilicon: true) == .cpu)
    #expect(SMCKeyCatalog.prefixRole(forKey: "Tg0D", appleSilicon: true) == .gpu)
    #expect(SMCKeyCatalog.prefixRole(forKey: "TCMz", appleSilicon: true) == nil)
    #expect(SMCKeyCatalog.prefixRole(forKey: "Ts0P", appleSilicon: true) == nil)
    // On Intel, Tp0P is the power supply, not the CPU.
    #expect(SMCKeyCatalog.prefixRole(forKey: "Tp0P", appleSilicon: false) == nil)
}

@Test func smcValuesDecode() {
    // 45.5 as a little-endian float.
    let bits = Float(45.5).bitPattern
    let flt = [UInt8(bits & 0xff), UInt8(bits >> 8 & 0xff), UInt8(bits >> 16 & 0xff), UInt8(bits >> 24)]
    #expect(SMCKeyCatalog.decode(type: "flt ", bytes: flt) == 45.5)
    // 0x2D80 is 45.5 in signed 8.8 fixed point.
    #expect(SMCKeyCatalog.decode(type: "sp78", bytes: [0x2D, 0x80]) == 45.5)
    #expect(SMCKeyCatalog.decode(type: "ui8 ", bytes: [1]) == nil)
    #expect(SMCKeyCatalog.decode(type: "flt ", bytes: [0, 0]) == nil)
}

@Test func invalidReadingsAreDropped() {
    #expect(!TemperatureSensor.isValid(0))
    #expect(!TemperatureSensor.isValid(-22))
    #expect(!TemperatureSensor.isValid(131))
    #expect(!TemperatureSensor.isValid(.nan))
    #expect(TemperatureSensor.isValid(45))
}

@Test func headlinesPickHottestPerRoleAndLeaveGapsEmpty() {
    let sensors = [
        TemperatureSensor(name: "Tp01", role: .cpu, celsius: 70, source: .smc),
        TemperatureSensor(name: "Tp05", role: .cpu, celsius: 80, source: .smc),
        TemperatureSensor(name: "Te05", role: .cpu, celsius: 60, source: .smc),
        TemperatureSensor(name: "TB0T", role: .battery, celsius: 33, source: .smc),
        TemperatureSensor(name: "gas gauge battery", role: .battery, celsius: 34, source: .hid),
        TemperatureSensor(name: "Ts0P", role: .enclosure, celsius: 31, source: .smc),
        TemperatureSensor(name: "PMU tdie1", role: .other, celsius: 99, source: .hid),
        TemperatureSensor(name: "broken", role: .gpu, celsius: -5, source: .hid),
    ]
    let headlines = TemperatureHeadlines(sensors: sensors)
    #expect(headlines.cpu == 80)
    #expect(headlines.cpuDetail == CPUTemperature(hottest: 80, average: 70, sensorCount: 3))
    #expect(headlines.battery == 34)
    #expect(headlines.enclosure == 31)
    #expect(headlines.gpu == nil)
    #expect(headlines.ssd == nil)
    #expect(headlines.ambient == nil)
    #expect(headlines.soc == nil)
    #expect(TemperatureHeadlines(sensors: []).isEmpty)
}

@Test func batteryRegistryUnits() {
    // Hundredths of a degree by default.
    #expect(TemperatureSampler.batteryRegistryCelsius(raw: 3055, reference: nil) == 30.55)
    #expect(TemperatureSampler.batteryRegistryCelsius(raw: 3055, reference: 31) == 30.55)
    // Tenths of a kelvin when that is what agrees with the battery's own sensor.
    let kelvin = TemperatureSampler.batteryRegistryCelsius(raw: 3100, reference: 37)
    #expect(kelvin.map { abs($0 - 36.85) < 0.001 } == true)
    #expect(TemperatureSampler.batteryRegistryCelsius(raw: 0, reference: nil) == nil)
}

// MARK: - Throttle signals

@Test func thermalPressureValues() {
    #expect(ThermalPressure(notifyState: 0) == .nominal)
    #expect(ThermalPressure(notifyState: 1) == .moderate)
    #expect(ThermalPressure(notifyState: 2) == .heavy)
    #expect(ThermalPressure(notifyState: 3) == .trapping)
    #expect(ThermalPressure(notifyState: 4) == .sleeping)
    #expect(ThermalPressure(notifyState: 10) == .light)
    #expect(ThermalPressure(notifyState: 30) == .heavy)
    #expect(ThermalPressure(notifyState: 7) == nil)
}

@Test func calmMacIsNotThrottling() {
    let reading = ThrottleReading(thermalState: 0, pressure: .nominal)
    #expect(reading.level == .none)
    #expect(!reading.isThrottling)
    #expect(reading.drivenBy.isEmpty)
    #expect(reading.signals == [.thermalState, .thermalPressure])
    #expect(reading.label == "Not throttling")
}

@Test func strongestSignalWins() {
    let reading = ThrottleReading(thermalState: 1, pressure: .heavy)
    #expect(reading.level == .moderate)
    #expect(reading.drivenBy == [.thermalPressure])

    let fair = ThrottleReading(thermalState: 1, pressure: .moderate)
    #expect(fair.level == .light)
    #expect(fair.drivenBy == [.thermalState, .thermalPressure])

    let serious = ThrottleReading(thermalState: 2, pressure: .heavy)
    #expect(serious.level == .heavy)
    #expect(serious.drivenBy == [.thermalState])
    #expect(ThrottleReading(thermalState: 0, pressure: .trapping).level == .heavy)
    #expect(ThrottleReading(thermalState: 0, pressure: .sleeping).level == .critical)

    #expect(ThrottleReading(thermalState: 3).level == .critical)
    #expect(ThrottleReading(thermalState: 1).level == .light)
}

@Test func speedLimitAndWarningCount() {
    let limited = ThrottleReading(thermalState: 0, speedLimitPercent: 70)
    #expect(limited.level == .moderate)
    #expect(limited.drivenBy == [.cpuSpeedLimit])
    #expect(limited.speedLimitPercent == 70)
    #expect(ThrottleReading(thermalState: 0, speedLimitPercent: 100).level == .none)
    #expect(ThrottleReading(thermalState: 0, speedLimitPercent: 20).level == .critical)
    #expect(ThrottleReading(thermalState: 0, thermalWarningLevel: 10).level == .critical)
    // Unknown warning value: reported, but not counted as a signal.
    let unknown = ThrottleReading(thermalState: 0, thermalWarningLevel: 255)
    #expect(unknown.level == .none)
    #expect(!unknown.signals.contains(.thermalWarning))
}

// MARK: - Throttle episodes

@Test func episodeRecordsOnsetAndPeak() {
    var tracker = ThrottleTracker()
    #expect(tracker.record(at(0), temperatures: temps(80), level: .none).isEmpty)
    let started = tracker.record(at(6), temperatures: temps(98, case: 40), level: .light)
    guard case .started(let episode)? = started.first else { Issue.record("no start"); return }
    #expect(episode.atStart == temps(98, case: 40))
    tracker.record(at(12), temperatures: temps(104, case: 42, battery: 36), level: .heavy)
    tracker.record(at(18), temperatures: temps(101, case: 44), level: .moderate)
    #expect(tracker.current?.isOngoing == true)
    #expect(tracker.current?.highestLevel == .heavy)

    tracker.record(at(24), temperatures: temps(90), level: .none)
    let ended = tracker.record(at(90), temperatures: temps(85), level: .none)
    guard case .ended(let done)? = ended.first else { Issue.record("no end"); return }
    #expect(done.start == at(6))
    #expect(done.end == at(24))
    #expect(done.highestLevel == .heavy)
    #expect(done.atStart.cpu == 98)
    #expect(done.peak == temps(104, case: 44, battery: 36))
    #expect(tracker.current == nil)
    #expect(tracker.episodes == [done])
}

@Test func flickeringBetweenLevelsMakesOneEpisode() {
    var tracker = ThrottleTracker()
    // Ten minutes of flipping between throttled and calm every 6 seconds.
    for step in 0..<100 {
        tracker.record(at(Double(step) * 6), temperatures: temps(95), level: step % 2 == 0 ? .light : .none)
    }
    // Then calm for long enough to end it.
    for step in 100..<120 { tracker.record(at(Double(step) * 6), temperatures: temps(85), level: .none) }
    #expect(tracker.episodes.count == 1)
    #expect(tracker.episodes.first?.start == at(0))
    #expect(tracker.episodes.first?.end == at(594))
}

@Test func loneBlipIsDiscarded() {
    var tracker = ThrottleTracker()
    tracker.record(at(0), temperatures: temps(95), level: .light)
    tracker.record(at(6), temperatures: temps(90), level: .none)
    let events = tracker.record(at(70), temperatures: temps(85), level: .none)
    guard case .discarded? = events.first else { Issue.record("expected discard, got \(events)"); return }
    #expect(tracker.episodes.isEmpty)
    #expect(tracker.current == nil)
}

@Test func sampleGapEndsEpisodeAtLastSample() {
    var tracker = ThrottleTracker()
    tracker.record(at(0), temperatures: temps(99), level: .moderate)
    tracker.record(at(30), temperatures: temps(100), level: .moderate)
    // The Mac slept for an hour and woke throttled again: two episodes, not one.
    let events = tracker.record(at(3630), temperatures: temps(97), level: .light)
    #expect(events.count == 2)
    #expect(tracker.episodes.first?.end == at(30))
    #expect(tracker.current?.start == at(3630))
}

@Test func outOfOrderSamplesAreIgnored() {
    var tracker = ThrottleTracker()
    tracker.record(at(10), temperatures: temps(99), level: .moderate)
    #expect(tracker.record(at(5), temperatures: temps(99), level: .none).isEmpty)
    #expect(tracker.current?.start == at(10))
}

@Test func thresholdCanIgnoreLightThrottling() {
    var tracker = ThrottleTracker(rules: .init(threshold: .moderate))
    tracker.record(at(0), temperatures: temps(95), level: .light)
    #expect(tracker.current == nil)
    tracker.record(at(6), temperatures: temps(99), level: .moderate)
    #expect(tracker.current?.start == at(6))
}

@Test func episodeListIsBoundedAndCodable() throws {
    var tracker = ThrottleTracker(rules: .init(capacity: 3))
    for index in 0..<5 {
        let base = Double(index) * 1000
        tracker.record(at(base), temperatures: temps(90 + Double(index)), level: .moderate)
        tracker.record(at(base + 30), temperatures: temps(100), level: .moderate)
        tracker.record(at(base + 36), temperatures: temps(80), level: .none)
        tracker.record(at(base + 100), temperatures: temps(80), level: .none)
    }
    #expect(tracker.episodes.count == 3)
    #expect(tracker.episodes.map(\.atStart.cpu) == [92, 93, 94])

    let data = try JSONEncoder().encode(tracker.episodes)
    let decoded = try JSONDecoder().decode([ThrottleEpisode].self, from: data)
    #expect(decoded == tracker.episodes)
    let restored = ThrottleTracker(episodes: decoded + decoded, rules: .init(capacity: 2))
    #expect(restored.episodes.count == 2)

    let whole = try JSONDecoder().decode(ThrottleTracker.self, from: JSONEncoder().encode(tracker))
    #expect(whole == tracker)
}

@Test func onsetSummaryUsesRecentEpisodes() {
    #expect(ThrottleTracker().onsetSummary() == nil)
    let onsets: [Double?] = [80, 97, nil, 99, 98, 101]
    let episodes = onsets.enumerated().map { index, cpu in
        ThrottleEpisode(start: at(Double(index) * 1000), end: at(Double(index) * 1000 + 60), highestLevel: .moderate,
                        atStart: temps(cpu), peak: temps(cpu))
    }
    let tracker = ThrottleTracker(episodes: episodes)
    let lastFour = tracker.onsetSummary(.cpu, last: 4)
    #expect(lastFour == ThrottleOnsetSummary(median: 98.5, lowest: 97, highest: 101, count: 4))
    let all = tracker.onsetSummary(.cpu, last: 10)
    #expect(all?.median == 98)
    #expect(all?.count == 5)
    #expect(tracker.onsetSummary(.enclosure)?.median == 35)
}

@Test func onsetSummaryIncludesTheCurrentEpisode() {
    var tracker = ThrottleTracker()
    tracker.record(at(0), temperatures: temps(96), level: .light)
    #expect(tracker.onsetSummary()?.median == 96)
    #expect(tracker.onsetSummary()?.count == 1)
}

// MARK: - History

@Test func historyKeepsTheNewestPointsInOrder() {
    var history = TemperatureHistory(capacity: 3)
    for index in 0..<5 {
        let headlines = TemperatureHeadlines(cpuDetail: CPUTemperature(hottest: 90 + Double(index), average: 80, sensorCount: 2),
                                             battery: index == 4 ? nil : 33.27)
        history.append(at(Double(index) * 6), headlines: headlines, level: index == 3 ? .heavy : .none)
    }
    let points = history.points
    #expect(history.count == 3)
    #expect(points.map(\.date) == [at(12), at(18), at(24)])
    #expect(points.map(\.cpu) == [92, 93, 94])
    #expect(points[0].battery == 33.3)
    #expect(points[2].battery == nil)
    #expect(points[1].level == .heavy)
    #expect(points[0].gpu == nil)
    #expect(history.points(since: at(18)).count == 2)
    history.removeAll()
    #expect(history.isEmpty)
}

@Test func historyPointsStaySmall() {
    #expect(TemperatureHistory.bytesPerPoint <= 24)
}

// MARK: - Live

/// The one live check: whatever this Mac reports must be sane. Passes with no sensors at all.
@Test func liveReadingsAreSane() {
    let sample = TemperatureSampler().sample(.allSensors)
    for sensor in sample.sensors { #expect(TemperatureSensor.isValid(sensor.celsius), "\(sensor.name)") }
    if let cpu = sample.headlines.cpuDetail { #expect(cpu.average <= cpu.hottest) }
    let reading = ThrottleSampler().read()
    #expect(reading.signals.contains(.thermalState))
}
