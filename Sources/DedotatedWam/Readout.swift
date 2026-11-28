import AppKit
import Foundation
import WamCore

/// Developer aid: the newer readings as text, for `--print-snapshot`. Everything here only reads.
enum Readout {
    /// Two looks two seconds apart, since CPU use is the difference between them.
    static func printCPUUsers() {
        let sampler = CPUSampler()
        var tracker = ProcessCPUTracker()
        func entries() -> [ProcessEntry] {
            ProcessCPU.merging(ProcessScanner.scan(), with: PSCPUSource.read(timeout: 1) ?? [])
        }
        _ = sampler.sample()
        _ = tracker.update(entries: entries(), at: Date())
        Thread.sleep(forTimeInterval: 2)
        let machine = ProcessCPU.machinePercent(from: sampler.sample())
        let now = entries()
        let usage = tracker.update(entries: now, at: Date())

        var units: [pid_t: Bool] = [:]
        var owners: [pid_t: ProcessOwner] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy != .prohibited {
            units[app.processIdentifier] = app.activationPolicy == .regular
            owners[app.processIdentifier] = ProcessOwner(name: app.localizedName ?? "pid \(app.processIdentifier)", isFrontmost: false)
        }
        print("using the CPU (100% is one core; the whole Mac is at \(Int(machine.rounded()))%):")
        for consumer in ProcessCPU.consumers(processes: now, usage: usage, units: units, owners: owners, machinePercent: machine).prefix(8) {
            let count = consumer.processCount > 1 ? " (\(consumer.processCount) processes)" : ""
            print("  \(String(format: "%6.1f%%", consumer.percent))  \(consumer.name)\(count)")
        }
    }

    /// Temperatures and whether macOS is holding the Mac back for heat.
    static func printHeat(_ heat: Heat) {
        let sample = TemperatureSampler().sample(.allSensors)
        let headlines = sample.headlines
        var parts: [String] = []
        if let cpu = headlines.cpuDetail {
            parts.append("CPU \(heat.string(cpu.hottest)) hottest, \(heat.string(cpu.average)) average over \(cpu.sensorCount) sensors")
        }
        for (name, value) in [("graphics", headlines.gpu), ("case", headlines.enclosure), ("battery", headlines.battery), ("storage", headlines.ssd), ("ambient", headlines.ambient)] {
            if let value { parts.append("\(name) \(heat.string(value))") }
        }
        print("heat (\(heat.unit.label)): " + (parts.isEmpty ? "no temperatures reported" : parts.joined(separator: " | ")) + " | \(sample.sensors.count) sensors in all")
        let throttle = ThrottleSampler().read()
        print("throttling: \(throttle.label.lowercased()) | signals: \(throttle.signals.map(\.rawValue).joined(separator: ", "))"
            + (throttle.pressure.map { " | pressure \($0)" } ?? "")
            + (throttle.speedLimitPercent.map { " | speed limit \($0)%" } ?? ""))
    }

    /// Space, speed over one second, swap, and what the cleaner would offer (sizes only, no names of files).
    static func printStorage() {
        for volume in VolumeReader.volumes() {
            let available = volume.availableBytes.map(DiskFormat.size) ?? "?"
            let total = volume.totalBytes.map(DiskFormat.size) ?? "?"
            let free = volume.freeBytes.map(DiskFormat.size) ?? "?"
            print("disk: \(volume.name) | \(available) available of \(total) | \(free) empty right now")
        }
        let io = DiskIOSampler()
        _ = io.sample()
        Thread.sleep(forTimeInterval: 1)
        if let sample = io.sample(), let read = sample.readPerSecond, let write = sample.writePerSecond {
            print("disk speed: reading \(DiskFormat.speed(read)), writing \(DiskFormat.speed(write)) | since startup \(DiskFormat.size(sample.totalRead)) read, \(DiskFormat.size(sample.totalWritten)) written")
        } else {
            print("disk speed: not reported")
        }
        let swap = SwapReader.read()
        print("swap: \(swap.usedBytes.map(ByteFormat.string) ?? "?") used of \(swap.allocatedBytes.map(ByteFormat.string) ?? "?")"
            + " | \(swap.fileCount.map(String.init) ?? "?") files, \(swap.bytesOnDisk.map(DiskFormat.size) ?? "?") on disk"
            + (swap.isEncrypted == true ? " | encrypted" : ""))

        let cleaner = Cleaner(home: FileManager.default.homeDirectoryForCurrentUser)
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let scan = cleaner.scan(categoryIDs: Set(cleaner.catalog.map(\.id)), running: running)
        print("the cleaner would offer \(DiskFormat.size(scan.totalBytes)) (looking only, nothing is removed):")
        for result in scan.categories where result.bytes > 0 {
            let category = cleaner.category(result.categoryID)
            print("  \(DiskFormat.size(result.bytes).padding(toLength: 10, withPad: " ", startingAt: 0)) \(category?.title ?? result.categoryID)\(category?.selectedByDefault == true ? "" : " (not ticked to begin with)")")
        }
        print("  left alone: \(scan.skipped.count) folders (app open, or not readable)")
    }
}
