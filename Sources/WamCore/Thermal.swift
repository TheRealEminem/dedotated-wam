import Foundation
import IOKit
import IOKit.pwr_mgt
import notify // libSystem's notify(3), part of Darwin

// MARK: - Temperatures

/// What a temperature sensor measures. A role is given only when the sensor's name or key makes
/// it clear; everything else is `.other`, listed under its raw name.
public enum TemperatureRole: String, Codable, Sendable, CaseIterable {
    case cpu
    case gpu
    /// The chip as a whole (a sensor named for the SoC), not a CPU core.
    case soc
    case battery
    /// The outside of the case: palm rest or skin sensors.
    case enclosure
    case ssd
    case ambient
    case other
}

/// Where a reading came from.
public enum TemperatureSource: String, Codable, Sendable {
    /// Apple silicon's HID temperature sensors.
    case hid
    /// The System Management Controller.
    case smc
    /// The battery's own registry entry (`AppleSmartBattery`).
    case batteryRegistry
}

public struct TemperatureSensor: Sendable, Equatable, Codable {
    /// The raw name: the HID product name or the four-character SMC key.
    public var name: String
    public var role: TemperatureRole
    public var celsius: Double
    public var source: TemperatureSource

    public init(name: String, role: TemperatureRole, celsius: Double, source: TemperatureSource) {
        self.name = name
        self.role = role
        self.celsius = celsius
        self.source = source
    }

    /// Plainly impossible readings (unplugged sensors report zero or below; a few report junk).
    public static func isValid(_ celsius: Double) -> Bool {
        celsius.isFinite && celsius > 0 && celsius <= 130
    }

    /// Role of an HID temperature sensor from its product name. Names differ between chip
    /// generations, so only names that say what they measure get a role.
    public static func role(forHIDName name: String) -> TemperatureRole {
        let lower = name.lowercased()
        if lower.contains("battery") { return .battery }
        if lower.contains("nand") || lower.contains("ssd") { return .ssd }
        if lower.contains("pacc") || lower.contains("eacc") || lower.contains("cpu") { return .cpu }
        if lower.contains("gpu") { return .gpu }
        if lower.hasPrefix("soc ") || lower.contains(" soc ") { return .soc }
        if lower.contains("skin") || lower.contains("palm") { return .enclosure }
        if lower.contains("ambient") { return .ambient }
        return .other
    }
}

/// The CPU figure, from every CPU core (or die) sensor read.
public struct CPUTemperature: Sendable, Equatable, Codable {
    /// The hottest CPU sensor. This is the headline.
    public var hottest: Double
    /// The mean over the same sensors.
    public var average: Double
    public var sensorCount: Int

    public init(hottest: Double, average: Double, sensorCount: Int) {
        self.hottest = hottest
        self.average = average
        self.sensorCount = sensorCount
    }
}

/// One figure per role, each nil when the Mac reports nothing for it. Every figure is the hottest
/// sensor of its role except `ambient`, which is the mean.
public struct TemperatureHeadlines: Sendable, Equatable, Codable {
    public var cpuDetail: CPUTemperature?
    public var gpu: Double?
    public var soc: Double?
    public var battery: Double?
    public var enclosure: Double?
    public var ssd: Double?
    public var ambient: Double?

    /// The hottest CPU sensor.
    public var cpu: Double? { cpuDetail?.hottest }

    public init(cpuDetail: CPUTemperature? = nil, gpu: Double? = nil, soc: Double? = nil, battery: Double? = nil,
                enclosure: Double? = nil, ssd: Double? = nil, ambient: Double? = nil) {
        self.cpuDetail = cpuDetail
        self.gpu = gpu
        self.soc = soc
        self.battery = battery
        self.enclosure = enclosure
        self.ssd = ssd
        self.ambient = ambient
    }

    public init(sensors: [TemperatureSensor]) {
        func values(_ role: TemperatureRole) -> [Double] {
            sensors.filter { $0.role == role && TemperatureSensor.isValid($0.celsius) }.map(\.celsius)
        }
        let cpus = values(.cpu)
        if let hottest = cpus.max() {
            cpuDetail = CPUTemperature(hottest: hottest, average: cpus.reduce(0, +) / Double(cpus.count), sensorCount: cpus.count)
        }
        gpu = values(.gpu).max()
        soc = values(.soc).max()
        battery = values(.battery).max()
        enclosure = values(.enclosure).max()
        ssd = values(.ssd).max()
        let ambients = values(.ambient)
        ambient = ambients.isEmpty ? nil : ambients.reduce(0, +) / Double(ambients.count)
    }

    public var isEmpty: Bool {
        cpuDetail == nil && gpu == nil && soc == nil && battery == nil && enclosure == nil && ssd == nil && ambient == nil
    }
}

public struct TemperatureSample: Sendable, Equatable {
    /// Every valid reading taken for this sample.
    public var sensors: [TemperatureSensor]
    public var headlines: TemperatureHeadlines

    public init(sensors: [TemperatureSensor]) {
        self.sensors = sensors
        self.headlines = TemperatureHeadlines(sensors: sensors)
    }
}

/// How much to read.
public enum TemperatureDetail: Sendable {
    /// Enough for every headline, from the cheapest source for each role. For the sampling loop.
    case headlines
    /// Every sensor the Mac exposes, `.other` ones included. For a details view.
    case allSensors
}

/// Reads the Mac's temperature sensors. Create one and keep it: system connections are opened once.
/// Safe to call from any queue; calls are serialized.
public final class TemperatureSampler: @unchecked Sendable {
    private let lock = NSLock()
    private let smc: SMCClient?
    private let smcKeys: [(key: SMCClient.Key, role: TemperatureRole)]
    private let hid: HIDTemperatureReader?
    /// HID services needed for roles the SMC does not cover.
    private let hidHeadlineIndices: [Int]
    private let batteryEntry: io_registry_entry_t

    /// True on Apple silicon, also when running translated.
    public static var isAppleSilicon: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }

    public init(appleSilicon: Bool = TemperatureSampler.isAppleSilicon) {
        let smc = SMCClient()
        var keys: [(SMCClient.Key, TemperatureRole)] = []
        if let smc {
            for (name, role) in SMCKeyCatalog.fixedKeys {
                if let key = smc.key(name) { keys.append((key, role)) }
            }
            if appleSilicon {
                for name in smc.allKeyNames() {
                    if let role = SMCKeyCatalog.prefixRole(forKey: name, appleSilicon: true), let key = smc.key(name) {
                        keys.append((key, role))
                    }
                }
            } else {
                for (name, role) in SMCKeyCatalog.intelKeys {
                    if let key = smc.key(name) { keys.append((key, role)) }
                }
                if !keys.contains(where: { $0.1 == .cpu }), let key = smc.key(SMCKeyCatalog.intelCPUProximity) {
                    keys.append((key, .cpu))
                }
            }
        }
        self.smc = keys.isEmpty ? nil : smc
        self.smcKeys = keys

        let hid = HIDTemperatureReader()
        self.hid = hid
        let covered = Set(keys.map(\.1))
        let services = hid?.services ?? []
        hidHeadlineIndices = services.indices.filter { services[$0].role != .other && !covered.contains(services[$0].role) }

        batteryEntry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    }

    deinit {
        if batteryEntry != 0 { IOObjectRelease(batteryEntry) }
    }

    public func sample(_ detail: TemperatureDetail = .headlines) -> TemperatureSample {
        lock.lock()
        defer { lock.unlock() }
        var sensors: [TemperatureSensor] = []
        if let smc {
            for (key, role) in smcKeys {
                if let celsius = smc.temperature(key), TemperatureSensor.isValid(celsius) {
                    sensors.append(TemperatureSensor(name: key.name, role: role, celsius: celsius, source: .smc))
                }
            }
        }
        if let hid {
            let indices = detail == .allSensors ? Array(hid.services.indices) : hidHeadlineIndices
            for index in indices {
                let service = hid.services[index]
                if let celsius = hid.temperature(service), TemperatureSensor.isValid(celsius) {
                    sensors.append(TemperatureSensor(name: service.name, role: service.role, celsius: celsius, source: .hid))
                }
            }
        }
        if batteryEntry != 0,
           let raw = (IORegistryEntryCreateCFProperty(batteryEntry, "Temperature" as CFString, kCFAllocatorDefault, 0)?
               .takeRetainedValue() as? NSNumber)?.intValue {
            let reference = sensors.filter { $0.role == .battery }.map(\.celsius).max()
            if let celsius = TemperatureSampler.batteryRegistryCelsius(raw: raw, reference: reference) {
                sensors.append(TemperatureSensor(name: "Temperature", role: .battery, celsius: celsius, source: .batteryRegistry))
            }
        }
        return TemperatureSample(sensors: sensors)
    }

    /// The battery registry's `Temperature` is in hundredths of a degree Celsius. Some gauges use
    /// tenths of a kelvin instead; when another battery sensor is available, the reading that
    /// agrees with it within 3 °C wins.
    public static func batteryRegistryCelsius(raw: Int, reference: Double?) -> Double? {
        let centi = Double(raw) / 100
        let deciKelvin = Double(raw) / 10 - 273.15
        if let reference, abs(centi - reference) > 3, abs(deciKelvin - reference) <= 3, TemperatureSensor.isValid(deciKelvin) {
            return deciKelvin
        }
        return TemperatureSensor.isValid(centi) ? centi : nil
    }
}

/// Apple silicon's HID temperature sensors, through the private `IOHIDEventSystemClient`
/// interface. Every symbol is looked up at run time: any missing one means no HID readings.
final class HIDTemperatureReader {
    private typealias CreateClient = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatching = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias CopyServices = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias CopyEvent = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias GetFloatValue = @convention(c) (AnyObject, Int32) -> Double

    struct Service {
        let client: AnyObject
        let name: String
        let role: TemperatureRole
    }

    private static let temperatureEventType: Int64 = 15
    private static let temperatureField = Int32(15 << 16)

    private let client: AnyObject
    private let copyEvent: CopyEvent
    private let getFloatValue: GetFloatValue
    let services: [Service]

    init?() {
        let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let createSymbol = dlsym(handle, "IOHIDEventSystemClientCreate"),
              let matchingSymbol = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
              let servicesSymbol = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
              let propertySymbol = dlsym(handle, "IOHIDServiceClientCopyProperty"),
              let eventSymbol = dlsym(handle, "IOHIDServiceClientCopyEvent"),
              let floatSymbol = dlsym(handle, "IOHIDEventGetFloatValue") else { return nil }
        let create = unsafeBitCast(createSymbol, to: CreateClient.self)
        let setMatching = unsafeBitCast(matchingSymbol, to: SetMatching.self)
        let copyServices = unsafeBitCast(servicesSymbol, to: CopyServices.self)
        let copyProperty = unsafeBitCast(propertySymbol, to: CopyProperty.self)
        copyEvent = unsafeBitCast(eventSymbol, to: CopyEvent.self)
        getFloatValue = unsafeBitCast(floatSymbol, to: GetFloatValue.self)

        guard let client = create(kCFAllocatorDefault)?.takeRetainedValue() else { return nil }
        self.client = client
        // Apple vendor page (0xFF00), temperature sensor usage (5).
        setMatching(client, ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 5] as CFDictionary)
        guard let list = copyServices(client)?.takeRetainedValue() as? [AnyObject], !list.isEmpty else { return nil }
        services = list.map { service in
            let name = (copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String) ?? "Unnamed sensor"
            return Service(client: service, name: name, role: TemperatureSensor.role(forHIDName: name))
        }
    }

    func temperature(_ service: Service) -> Double? {
        guard let event = copyEvent(service.client, HIDTemperatureReader.temperatureEventType, 0, 0)?.takeRetainedValue() else {
            return nil
        }
        return getFloatValue(event, HIDTemperatureReader.temperatureField)
    }
}

// MARK: - Throttling

/// How hard macOS is holding the Mac back because of heat.
public enum ThrottleLevel: Int, Codable, Sendable, Comparable, CaseIterable {
    case none = 0
    case light
    case moderate
    case heavy
    case critical

    public static func < (lhs: ThrottleLevel, rhs: ThrottleLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String {
        switch self {
        case .none: return "Not throttling"
        case .light: return "Slightly throttled"
        case .moderate: return "Throttled"
        case .heavy: return "Heavily throttled"
        case .critical: return "Severely throttled"
        }
    }
}

/// The system thermal pressure level, published through the Darwin notification
/// `com.apple.system.thermalpressurelevel`.
public enum ThermalPressure: Int, Codable, Sendable, Comparable {
    case nominal = 0
    case light
    case moderate
    case heavy
    case trapping
    case sleeping

    public static func < (lhs: ThermalPressure, rhs: ThermalPressure) -> Bool { lhs.rawValue < rhs.rawValue }

    /// macOS publishes 0 to 4 (nominal, moderate, heavy, trapping, sleeping); other Apple systems
    /// use 0, 10, 20, 30, 40 and 50 with "light" at 10. Both are accepted; anything else is unknown.
    public init?(notifyState: UInt64) {
        switch notifyState {
        case 0: self = .nominal
        case 1, 20: self = .moderate
        case 2, 30: self = .heavy
        case 3, 40: self = .trapping
        case 4, 50: self = .sleeping
        case 10: self = .light
        default: return nil
        }
    }

    /// One step milder than the names suggest: a fanless Mac under sustained load sits at
    /// "moderate" or "heavy" pressure while `thermalState` still says only "fair", and pressure
    /// stays raised for minutes after the load ends.
    public var throttleLevel: ThrottleLevel {
        switch self {
        case .nominal: return .none
        case .light, .moderate: return .light
        case .heavy: return .moderate
        case .trapping: return .heavy
        case .sleeping: return .critical
        }
    }
}

/// The signals a throttle reading can come from.
public enum ThrottleSignal: String, Codable, Sendable {
    /// `ProcessInfo.thermalState`.
    case thermalState
    /// The system thermal pressure level.
    case thermalPressure
    /// `CPU_Speed_Limit` from `IOPMCopyCPUPowerStatus` (Intel Macs).
    case cpuSpeedLimit
    /// `IOPMGetThermalWarningLevel`.
    case thermalWarning
}

/// The current thermal condition, folded into one level.
public struct ThrottleReading: Sendable, Equatable {
    public var level: ThrottleLevel
    /// Signals the Mac reported this time.
    public var signals: [ThrottleSignal]
    /// Signals that put the level where it is. Empty when not throttling.
    public var drivenBy: [ThrottleSignal]
    /// 0 nominal, 1 fair, 2 serious, 3 critical (`ProcessInfo.ThermalState.rawValue`).
    public var thermalState: Int
    public var pressure: ThermalPressure?
    /// Percent of full CPU speed allowed, where the Mac reports it.
    public var speedLimitPercent: Int?
    /// CPUs left online, where the Mac reports it.
    public var availableCPUs: Int?
    /// Percent of CPU time the scheduler allows, where the Mac reports it.
    public var schedulerLimitPercent: Int?
    /// Raw `IOPMGetThermalWarningLevel` value, where the Mac reports it.
    public var thermalWarningLevel: UInt32?

    public var label: String { level.label }
    public var isThrottling: Bool { level > .none }

    public init(thermalState: Int, pressure: ThermalPressure? = nil, speedLimitPercent: Int? = nil, availableCPUs: Int? = nil,
                schedulerLimitPercent: Int? = nil, thermalWarningLevel: UInt32? = nil) {
        self.thermalState = thermalState
        self.pressure = pressure
        self.speedLimitPercent = speedLimitPercent
        self.availableCPUs = availableCPUs
        self.schedulerLimitPercent = schedulerLimitPercent
        self.thermalWarningLevel = thermalWarningLevel

        var levels: [(ThrottleSignal, ThrottleLevel)] = [(.thermalState, ThrottleReading.level(thermalState: thermalState))]
        if let pressure { levels.append((.thermalPressure, pressure.throttleLevel)) }
        if let speedLimitPercent { levels.append((.cpuSpeedLimit, ThrottleReading.level(speedLimitPercent: speedLimitPercent))) }
        if let thermalWarningLevel, let level = ThrottleReading.level(thermalWarning: thermalWarningLevel) {
            levels.append((.thermalWarning, level))
        }
        let level = levels.map(\.1).max() ?? .none
        self.level = level
        signals = levels.map(\.0)
        drivenBy = level == .none ? [] : levels.filter { $0.1 == level }.map(\.0)
    }

    /// fair: slightly elevated; serious: performance is cut; critical: cut hard.
    static func level(thermalState: Int) -> ThrottleLevel {
        switch thermalState {
        case ...0: return .none
        case 1: return .light
        case 2: return .heavy
        default: return .critical
        }
    }

    static func level(speedLimitPercent: Int) -> ThrottleLevel {
        switch speedLimitPercent {
        case 100...: return .none
        case 85...: return .light
        case 60...: return .moderate
        case 30...: return .heavy
        default: return .critical
        }
    }

    /// IOPM.h: 0 normal, 5 danger, 10 critical, 100 warning, 110 trap, 255 unknown.
    static func level(thermalWarning: UInt32) -> ThrottleLevel? {
        switch thermalWarning {
        case 0: return ThrottleLevel.none
        case 5, 100: return .moderate
        case 10, 110: return .critical
        default: return nil
        }
    }
}

/// Reads the throttle signals. Cheap enough for every tick (well under a millisecond).
public final class ThrottleSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var pressureToken: Int32 = 0
    private let hasPressureToken: Bool

    public init() {
        var token: Int32 = 0
        hasPressureToken = notify_register_check("com.apple.system.thermalpressurelevel", &token) == UInt32(NOTIFY_STATUS_OK)
        pressureToken = token
    }

    deinit {
        if hasPressureToken { notify_cancel(pressureToken) }
    }

    public func read() -> ThrottleReading {
        lock.lock()
        defer { lock.unlock() }
        var pressure: ThermalPressure?
        if hasPressureToken {
            var state: UInt64 = 0
            if notify_get_state(pressureToken, &state) == UInt32(NOTIFY_STATUS_OK) { pressure = ThermalPressure(notifyState: state) }
        }

        var speed: Int?, cpus: Int?, scheduler: Int?
        var status: Unmanaged<CFDictionary>?
        if IOPMCopyCPUPowerStatus(&status) == kIOReturnSuccess, let dictionary = status?.takeRetainedValue() as? [String: Any] {
            func percent(_ key: String) -> Int? {
                guard let value = (dictionary[key] as? NSNumber)?.intValue, (0...100).contains(value) else { return nil }
                return value
            }
            speed = percent(kIOPMCPUPowerLimitProcessorSpeedKey)
            scheduler = percent(kIOPMCPUPowerLimitSchedulerTimeKey)
            if let count = (dictionary[kIOPMCPUPowerLimitProcessorCountKey] as? NSNumber)?.intValue, count > 0 { cpus = count }
        }

        var warning: UInt32 = 0
        let warningLevel: UInt32? = IOPMGetThermalWarningLevel(&warning) == kIOReturnSuccess ? warning : nil

        return ThrottleReading(thermalState: ProcessInfo.processInfo.thermalState.rawValue, pressure: pressure,
                               speedLimitPercent: speed, availableCPUs: cpus, schedulerLimitPercent: scheduler,
                               thermalWarningLevel: warningLevel)
    }
}

// MARK: - Throttle episodes

/// The temperatures kept with a throttle episode.
public struct ThrottleTemperatures: Codable, Sendable, Equatable {
    public var cpu: Double?
    public var enclosure: Double?
    public var battery: Double?

    public init(cpu: Double? = nil, enclosure: Double? = nil, battery: Double? = nil) {
        self.cpu = cpu
        self.enclosure = enclosure
        self.battery = battery
    }

    public init(_ headlines: TemperatureHeadlines) {
        self.init(cpu: headlines.cpu, enclosure: headlines.enclosure, battery: headlines.battery)
    }

    /// The higher of each figure.
    func peak(with other: ThrottleTemperatures) -> ThrottleTemperatures {
        func higher(_ a: Double?, _ b: Double?) -> Double? {
            guard let a else { return b }
            guard let b else { return a }
            return max(a, b)
        }
        return ThrottleTemperatures(cpu: higher(cpu, other.cpu), enclosure: higher(enclosure, other.enclosure),
                                    battery: higher(battery, other.battery))
    }

    public subscript(field: ThrottleTemperatureField) -> Double? {
        switch field {
        case .cpu: return cpu
        case .enclosure: return enclosure
        case .battery: return battery
        }
    }
}

public enum ThrottleTemperatureField: String, Codable, Sendable {
    case cpu, enclosure, battery
}

/// One spell of throttling.
public struct ThrottleEpisode: Codable, Sendable, Equatable, Identifiable {
    public var start: Date
    /// Nil while it is still going on.
    public var end: Date?
    public var highestLevel: ThrottleLevel
    /// Temperatures at the moment it began.
    public var atStart: ThrottleTemperatures
    /// The highest of each temperature while throttled.
    public var peak: ThrottleTemperatures

    public var id: Date { start }
    public var isOngoing: Bool { end == nil }

    public init(start: Date, end: Date? = nil, highestLevel: ThrottleLevel, atStart: ThrottleTemperatures, peak: ThrottleTemperatures) {
        self.start = start
        self.end = end
        self.highestLevel = highestLevel
        self.atStart = atStart
        self.peak = peak
    }

    public func duration(until now: Date) -> TimeInterval {
        (end ?? now).timeIntervalSince(start)
    }
}

/// "At about what temperature has throttling started here."
public struct ThrottleOnsetSummary: Sendable, Equatable {
    public var median: Double
    public var lowest: Double
    public var highest: Double
    /// Episodes the figures come from.
    public var count: Int
}

public enum ThrottleTrackerEvent: Sendable, Equatable {
    case started(ThrottleEpisode)
    /// Finished and kept in `episodes`.
    case ended(ThrottleEpisode)
    /// Finished but too short to keep.
    case discarded(ThrottleEpisode)
}

/// Turns a stream of (date, temperatures, throttle level) into throttle episodes. No system calls.
///
/// Flicker rule: a calm spell shorter than `mergeGap` does not end an episode, so a Mac that goes
/// back and forth between levels makes one episode, not dozens. An episode ends at the first calm
/// sample of a calm spell that lasted `mergeGap`. Episodes shorter than `minimumDuration` (a lone
/// blip) are dropped. A gap in samples longer than `maximumSampleGap` (the Mac slept, the app was
/// closed) ends an episode at the last sample before the gap.
public struct ThrottleTracker: Codable, Sendable, Equatable {
    public struct Rules: Codable, Sendable, Equatable {
        /// This level or above counts as throttling.
        public var threshold: ThrottleLevel
        public var mergeGap: TimeInterval
        public var minimumDuration: TimeInterval
        public var maximumSampleGap: TimeInterval
        /// Finished episodes kept; the oldest go first.
        public var capacity: Int

        public init(threshold: ThrottleLevel = .light, mergeGap: TimeInterval = 60, minimumDuration: TimeInterval = 10,
                    maximumSampleGap: TimeInterval = 300, capacity: Int = 50) {
            self.threshold = threshold
            self.mergeGap = mergeGap
            self.minimumDuration = minimumDuration
            self.maximumSampleGap = maximumSampleGap
            self.capacity = max(1, capacity)
        }
    }

    public var rules: Rules
    /// Finished episodes, oldest first, at most `rules.capacity`.
    public private(set) var episodes: [ThrottleEpisode]
    /// The episode going on now, if any.
    public private(set) var current: ThrottleEpisode?
    private var calmSince: Date?
    private var lastSample: Date?

    public init(episodes: [ThrottleEpisode] = [], rules: Rules = Rules()) {
        self.rules = rules
        self.episodes = Array(episodes.filter { $0.end != nil }.sorted { $0.start < $1.start }.suffix(rules.capacity))
    }

    /// Finished episodes followed by the current one.
    public var allEpisodes: [ThrottleEpisode] { episodes + (current.map { [$0] } ?? []) }

    /// Feed one sample. Samples older than the last one are ignored.
    @discardableResult
    public mutating func record(_ date: Date, temperatures: ThrottleTemperatures, level: ThrottleLevel) -> [ThrottleTrackerEvent] {
        if let lastSample, date < lastSample { return [] }
        var events: [ThrottleTrackerEvent] = []
        if let lastSample, current != nil, date.timeIntervalSince(lastSample) > rules.maximumSampleGap {
            events.append(close(at: calmSince ?? lastSample))
        }
        lastSample = date

        if level >= rules.threshold {
            calmSince = nil
            if var episode = current {
                episode.highestLevel = max(episode.highestLevel, level)
                episode.peak = episode.peak.peak(with: temperatures)
                current = episode
            } else {
                let episode = ThrottleEpisode(start: date, highestLevel: level, atStart: temperatures, peak: temperatures)
                current = episode
                events.append(.started(episode))
            }
        } else if current != nil {
            let since = calmSince ?? date
            calmSince = since
            if date.timeIntervalSince(since) >= rules.mergeGap {
                events.append(close(at: since))
            }
        }
        return events
    }

    private mutating func close(at end: Date) -> ThrottleTrackerEvent {
        guard var episode = current else { preconditionFailure("no episode to close") }
        episode.end = max(end, episode.start)
        current = nil
        calmSince = nil
        guard episode.duration(until: end) >= rules.minimumDuration else { return .discarded(episode) }
        episodes.append(episode)
        if episodes.count > rules.capacity { episodes.removeFirst(episodes.count - rules.capacity) }
        return .ended(episode)
    }

    /// The median temperature at which the last `last` episodes (the current one included) began,
    /// with the range and how many episodes had that figure. Nil when none had it.
    public func onsetSummary(_ field: ThrottleTemperatureField = .cpu, last: Int = 10) -> ThrottleOnsetSummary? {
        let values = allEpisodes.compactMap { $0.atStart[field] }.suffix(max(1, last)).sorted()
        guard let lowest = values.first, let highest = values.last else { return nil }
        let middle = values.count / 2
        let median = values.count % 2 == 1 ? values[middle] : (values[middle - 1] + values[middle]) / 2
        return ThrottleOnsetSummary(median: median, lowest: lowest, highest: highest, count: values.count)
    }
}

// MARK: - Temperature history

/// One point of `TemperatureHistory`.
public struct TemperatureHistoryPoint: Sendable, Equatable {
    public var date: Date
    public var cpu: Double?
    public var gpu: Double?
    public var soc: Double?
    public var enclosure: Double?
    public var battery: Double?
    public var ssd: Double?
    public var level: ThrottleLevel
}

/// A fixed-size ring of headline temperatures and throttle levels, for a chart.
///
/// Each point is stored in 24 bytes (time as a Double, each temperature as tenths of a degree in an
/// Int16, the level in a byte). Fed every 6 seconds, an hour is 600 points, about 14 KB; the
/// default capacity of 3600 points (6 hours) is about 86 KB and is reserved up front.
public struct TemperatureHistory: Sendable, Equatable {
    struct Packed: Sendable, Equatable {
        var time: Double
        var cpu: Int16
        var gpu: Int16
        var soc: Int16
        var enclosure: Int16
        var battery: Int16
        var ssd: Int16
        var level: UInt8
    }

    private static let missing = Int16.min
    public static var bytesPerPoint: Int { MemoryLayout<Packed>.stride }

    public let capacity: Int
    private var storage: [Packed] = []
    /// Index of the oldest point once the ring is full.
    private var head = 0

    public init(capacity: Int = 3600) {
        self.capacity = max(1, capacity)
        storage.reserveCapacity(self.capacity)
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }

    public mutating func append(_ date: Date, headlines: TemperatureHeadlines, level: ThrottleLevel) {
        func pack(_ value: Double?) -> Int16 {
            guard let value, TemperatureSensor.isValid(value) else { return TemperatureHistory.missing }
            return Int16((value * 10).rounded())
        }
        let point = Packed(time: date.timeIntervalSinceReferenceDate, cpu: pack(headlines.cpu), gpu: pack(headlines.gpu),
                           soc: pack(headlines.soc), enclosure: pack(headlines.enclosure), battery: pack(headlines.battery),
                           ssd: pack(headlines.ssd), level: UInt8(level.rawValue))
        if storage.count < capacity {
            storage.append(point)
        } else {
            storage[head] = point
            head = (head + 1) % capacity
        }
    }

    /// Oldest first.
    public var points: [TemperatureHistoryPoint] { points(since: nil) }

    /// Points at or after `date`, oldest first.
    public func points(since date: Date?) -> [TemperatureHistoryPoint] {
        func unpack(_ value: Int16) -> Double? { value == TemperatureHistory.missing ? nil : Double(value) / 10 }
        let cutoff = date?.timeIntervalSinceReferenceDate ?? -.infinity
        let ordered = storage[head...] + storage[..<head]
        return ordered.filter { $0.time >= cutoff }.map {
            TemperatureHistoryPoint(date: Date(timeIntervalSinceReferenceDate: $0.time), cpu: unpack($0.cpu), gpu: unpack($0.gpu),
                                    soc: unpack($0.soc), enclosure: unpack($0.enclosure), battery: unpack($0.battery),
                                    ssd: unpack($0.ssd), level: ThrottleLevel(rawValue: Int($0.level)) ?? .none)
        }
    }

    public mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        head = 0
    }
}
