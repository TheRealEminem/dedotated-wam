import Foundation
import IOKit
import IOKit.ps

/// Power flowing in and out of the Mac, in watts. Every part is optional: older Macs report less.
public struct BatteryPower: Sendable, Equatable {
    /// Into the battery when positive, out of it when negative.
    public var batteryWatts: Double?
    /// What the charger is rated for.
    public var adapterWatts: Int?
    /// Arriving from the charger right now.
    public var inputWatts: Double?
    /// What the Mac itself is using.
    public var systemWatts: Double?

    public init(batteryWatts: Double? = nil, adapterWatts: Int? = nil, inputWatts: Double? = nil, systemWatts: Double? = nil) {
        self.batteryWatts = batteryWatts
        self.adapterWatts = adapterWatts
        self.inputWatts = inputWatts
        self.systemWatts = systemWatts
    }

    /// Reads the battery's own registry entry (`AppleSmartBattery`): millivolts, milliamps and milliwatts.
    public init(registry: [String: Any]) {
        func whole(_ value: Any?) -> Int64? { (value as? NSNumber)?.int64Value }

        // Some Macs report a draining current as a huge unsigned number; read as signed it is right.
        if let millivolts = whole(registry["Voltage"]), let milliamps = whole(registry["Amperage"]),
           (1...30_000).contains(millivolts), abs(milliamps) <= 30_000 {
            batteryWatts = Double(millivolts) * Double(milliamps) / 1_000_000
        }
        if let adapter = registry["AdapterDetails"] as? [String: Any], let watts = whole(adapter["Watts"]), watts > 0 {
            adapterWatts = Int(watts)
        }
        if let telemetry = registry["PowerTelemetryData"] as? [String: Any] {
            if let milliwatts = whole(telemetry["SystemPowerIn"]), (1...500_000).contains(milliwatts) { inputWatts = Double(milliwatts) / 1000 }
            if let milliwatts = whole(telemetry["SystemLoad"]), (1...500_000).contains(milliwatts) { systemWatts = Double(milliwatts) / 1000 }
        }
    }

    public var isEmpty: Bool { batteryWatts == nil && adapterWatts == nil && inputWatts == nil && systemWatts == nil }

    /// Evens out the jitter between two readings. A reading that changed direction (plugged in,
    /// unplugged) is taken as it is.
    public func smoothed(after previous: BatteryPower?) -> BatteryPower {
        guard let previous else { return self }
        func blend(_ new: Double?, _ old: Double?) -> Double? {
            guard let new, let old, (new < 0) == (old < 0) else { return new }
            return (new + old) / 2
        }
        var result = self
        result.batteryWatts = blend(batteryWatts, previous.batteryWatts)
        result.inputWatts = blend(inputWatts, previous.inputWatts)
        result.systemWatts = blend(systemWatts, previous.systemWatts)
        return result
    }

    /// "8.5 W" below ten watts, "26 W" above.
    public static func format(_ watts: Double) -> String {
        let size = abs(watts)
        return size < 9.95 ? String(format: "%.1f W", size) : "\(Int(size.rounded())) W"
    }
}

/// The internal battery, if this Mac has one.
public struct BatterySample: Sendable, Equatable {
    /// 0 to 100.
    public var percent: Int
    public var isCharging: Bool
    /// Plugged in, whether or not it is charging.
    public var onAC: Bool
    /// Minutes until empty (on battery) or until full (charging). Nil while macOS is still working it out.
    public var minutesRemaining: Int?
    /// Charge rate and charger details, where the Mac reports them.
    public var power: BatteryPower?

    public init(percent: Int, isCharging: Bool, onAC: Bool, minutesRemaining: Int? = nil, power: BatteryPower? = nil) {
        self.percent = percent
        self.isCharging = isCharging
        self.onAC = onAC
        self.minutesRemaining = minutesRemaining
        self.power = power
    }

    public var fraction: Double { Double(min(100, max(0, percent))) / 100 }

    /// 0 fine, 1 low, 2 nearly empty. Only counts while running on battery.
    public var severity: Int {
        if onAC { return 0 }
        if percent <= 10 { return 2 }
        return percent <= 20 ? 1 : 0
    }

    public var stateLabel: String {
        if isCharging { return "Charging" }
        return onAC ? "Plugged in" : "On battery"
    }

    /// "2:15 until empty", "0:40 until full", or nil when there is no estimate.
    public var remainingLabel: String? {
        guard let minutes = minutesRemaining, minutes > 0, !(onAC && !isCharging) else { return nil }
        return String(format: "%d:%02d until %@", minutes / 60, minutes % 60, isCharging ? "full" : "empty")
    }

    /// "Charging at 8.5 W · 27 W charger · Mac using 17 W", "Draining at 12 W", or nil when the
    /// Mac reports none of it. A charger too weak for the load shows as draining while plugged in.
    public var powerLabel: String? {
        guard let power else { return nil }
        var parts: [String] = []
        if let watts = power.batteryWatts {
            if watts >= 0.5 {
                parts.append("Charging at \(BatteryPower.format(watts))")
            } else if watts <= -0.5 {
                parts.append("Draining at \(BatteryPower.format(watts))")
            }
        }
        if onAC {
            if let adapter = power.adapterWatts { parts.append("\(adapter) W charger") }
            if let system = power.systemWatts { parts.append("Mac using \(BatteryPower.format(system))") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

public enum BatterySampler {
    /// Nil on Macs without a battery.
    public static func sample() -> BatterySample? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  description[kIOPSIsPresentKey] as? Bool ?? true,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }

            let isCharging = description[kIOPSIsChargingKey] as? Bool ?? false
            let onAC = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let minutes = description[isCharging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? Int
            return BatterySample(
                percent: Int((Double(current) / Double(maximum) * 100).rounded()),
                isCharging: isCharging,
                onAC: onAC,
                minutesRemaining: (minutes ?? -1) > 0 ? minutes : nil,
                power: power()
            )
        }
        return nil
    }

    /// The watt readings, straight from the battery's registry entry. Nil when there are none.
    public static func power() -> BatteryPower? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var registry: [String: Any] = [:]
        for key in ["Voltage", "Amperage", "AdapterDetails", "PowerTelemetryData"] {
            if let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                registry[key] = value
            }
        }
        let power = BatteryPower(registry: registry)
        return power.isEmpty ? nil : power
    }
}
