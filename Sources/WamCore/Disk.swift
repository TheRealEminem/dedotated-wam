import Darwin
import Foundation
import IOKit

// MARK: - Volumes

/// A disk a person would recognise in Finder: the startup disk or a drive they plugged in.
public struct DiskVolume: Sendable, Equatable, Identifiable {
    /// The mount path, which is unique while the volume is mounted.
    public var id: String { mountPath }
    public var name: String
    public var mountPath: String
    public var totalBytes: UInt64?
    /// What Finder shows as "Available": free space plus what macOS can purge on demand
    /// (local snapshots, iCloud copies that can be downloaded again, caches).
    public var availableBytes: UInt64?
    /// Free space with nothing purged, the figure `df` shows as "Avail".
    public var freeBytes: UInt64?
    public var isStartup: Bool
    /// Inside the Mac, as opposed to a plugged-in drive. Nil when the system does not say.
    public var isInternal: Bool?
    public var isEjectable: Bool
    public var isDiskImage: Bool

    public init(
        name: String, mountPath: String, totalBytes: UInt64? = nil, availableBytes: UInt64? = nil,
        freeBytes: UInt64? = nil, isStartup: Bool = false, isInternal: Bool? = nil,
        isEjectable: Bool = false, isDiskImage: Bool = false
    ) {
        self.name = name
        self.mountPath = mountPath
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.freeBytes = freeBytes
        self.isStartup = isStartup
        self.isInternal = isInternal
        self.isEjectable = isEjectable
        self.isDiskImage = isDiskImage
    }

    /// Space macOS would hand back if it needed to: Available minus plain free.
    public var purgeableBytes: UInt64? {
        guard let availableBytes, let freeBytes else { return nil }
        return availableBytes > freeBytes ? availableBytes - freeBytes : 0
    }

    /// Total minus Available, which is how Finder counts "used".
    public var usedBytes: UInt64? {
        guard let totalBytes, let available = availableBytes ?? freeBytes else { return nil }
        return totalBytes > available ? totalBytes - available : 0
    }

    public var usedFraction: Double? {
        guard let totalBytes, totalBytes > 0, let usedBytes else { return nil }
        return min(1, Double(usedBytes) / Double(totalBytes))
    }
}

public enum VolumeReader {
    /// The volumes worth showing, the startup disk first and the rest by name. Network shares,
    /// the hidden APFS system volumes (VM, Preboot, Recovery and so on) and anything mounted
    /// hidden are left out. Disk images are left out unless asked for: they come and go with
    /// installers and their space is really space on another disk.
    public static func volumes(includeDiskImages: Bool = false) -> [DiskVolume] {
        let keys: [URLResourceKey] = [
            .volumeLocalizedNameKey, .volumeNameKey, .volumeIsLocalKey, .volumeIsBrowsableKey,
            .volumeIsRootFileSystemKey, .volumeIsInternalKey, .volumeIsEjectableKey,
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return []
        }
        var result: [DiskVolume] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let path = url.path
            let isDiskImage = DiskRegistry.isDiskImage(mountPath: path)
            guard shouldList(
                mountPath: path,
                isLocal: values.volumeIsLocal,
                isBrowsable: values.volumeIsBrowsable,
                isDiskImage: isDiskImage,
                includeDiskImages: includeDiskImages
            ) else { continue }

            func bytes(_ value: Int?) -> UInt64? { value.flatMap { $0 >= 0 ? UInt64($0) : nil } }
            func bytes(_ value: Int64?) -> UInt64? { value.flatMap { $0 >= 0 ? UInt64($0) : nil } }
            let isStartup = values.volumeIsRootFileSystem ?? (path == "/")
            result.append(DiskVolume(
                name: values.volumeLocalizedName ?? values.volumeName ?? url.lastPathComponent,
                mountPath: path,
                totalBytes: bytes(values.volumeTotalCapacity),
                // The "important usage" figure is the one Finder shows. A volume that does not
                // support it (some external formats) reports nothing, so fall back to plain free.
                availableBytes: bytes(values.volumeAvailableCapacityForImportantUsage) ?? bytes(values.volumeAvailableCapacity),
                freeBytes: bytes(values.volumeAvailableCapacity),
                isStartup: isStartup,
                isInternal: values.volumeIsInternal,
                isEjectable: values.volumeIsEjectable ?? false,
                isDiskImage: isDiskImage
            ))
        }
        return sorted(result)
    }

    /// The listing rule, separated out so it can be tested without real disks.
    public static func shouldList(mountPath: String, isLocal: Bool?, isBrowsable: Bool?, isDiskImage: Bool, includeDiskImages: Bool) -> Bool {
        if isLocal != true { return false }            // network shares, or unknown
        if isBrowsable == false { return false }       // mounted hidden ("nobrowse")
        if mountPath == "/dev" || mountPath.hasPrefix("/System/Volumes/") || mountPath.hasPrefix("/private/") { return false }
        if isDiskImage && !includeDiskImages { return false }
        return true
    }

    /// The startup disk first, then by name.
    public static func sorted(_ volumes: [DiskVolume]) -> [DiskVolume] {
        volumes.sorted { a, b in
            if a.isStartup != b.isStartup { return a.isStartup }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

// MARK: - Read and write speed

/// Disk traffic summed over the physical drives.
public struct DiskIOSample: Sendable, Equatable {
    /// Bytes per second since the previous sample. Nil on the first sample, or when the counters
    /// could not be compared (a drive reset its counters, or the interval was unusable).
    public var readPerSecond: Double?
    public var writePerSecond: Double?
    /// Bytes moved since each drive appeared (usually since startup).
    public var totalRead: UInt64
    public var totalWritten: UInt64
    /// Physical drives that were read.
    public var driveCount: Int

    public init(readPerSecond: Double? = nil, writePerSecond: Double? = nil, totalRead: UInt64 = 0, totalWritten: UInt64 = 0, driveCount: Int = 0) {
        self.readPerSecond = readPerSecond
        self.writePerSecond = writePerSecond
        self.totalRead = totalRead
        self.totalWritten = totalWritten
        self.driveCount = driveCount
    }
}

/// Cumulative counters of one drive.
public struct DriveCounters: Sendable, Equatable {
    public var bytesRead: UInt64
    public var bytesWritten: UInt64

    public init(bytesRead: UInt64, bytesWritten: UInt64) {
        self.bytesRead = bytesRead
        self.bytesWritten = bytesWritten
    }
}

/// Turns the drives' cumulative counters into speeds. Keep one instance and call `sample()`
/// every few seconds; it is not thread-safe, so call it from one queue.
public final class DiskIOSampler {
    /// Faster than any drive a Mac can have attached; a rate above it means a counter glitch.
    public static let ceilingBytesPerSecond: Double = 100 * 1_000_000_000

    private var previous: [UInt64: DriveCounters]?
    private var previousTime: TimeInterval = 0
    private let clock: () -> TimeInterval

    public init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    /// Nil when there is no physical drive to read.
    public func sample() -> DiskIOSample? {
        sample(counters: DiskRegistry.driveCounters())
    }

    /// The same, from counters keyed by a stable per-drive id. Used by the tests.
    public func sample(counters: [UInt64: DriveCounters]) -> DiskIOSample? {
        let now = clock()
        defer {
            previous = counters
            previousTime = now
        }
        guard !counters.isEmpty else { return nil }
        var result = DiskIOSample(
            totalRead: counters.values.reduce(0) { $0 &+ $1.bytesRead },
            totalWritten: counters.values.reduce(0) { $0 &+ $1.bytesWritten },
            driveCount: counters.count
        )
        if let previous, let rates = Self.rates(previous: previous, current: counters, seconds: now - previousTime) {
            result.readPerSecond = rates.read
            result.writePerSecond = rates.write
        }
        return result
    }

    /// Bytes per second between two readings. Only drives present in both count, so a drive
    /// that appears or vanishes adds nothing. A counter that went backwards (reset) counts as
    /// zero for that drive. Nil when the interval is unusable or the result is absurd.
    public static func rates(previous: [UInt64: DriveCounters], current: [UInt64: DriveCounters], seconds: Double) -> (read: Double, write: Double)? {
        guard seconds.isFinite, seconds >= 0.05 else { return nil }
        var read: UInt64 = 0
        var written: UInt64 = 0
        var compared = 0
        for (id, now) in current {
            guard let before = previous[id] else { continue }
            compared += 1
            if now.bytesRead >= before.bytesRead { read &+= now.bytesRead - before.bytesRead }
            if now.bytesWritten >= before.bytesWritten { written &+= now.bytesWritten - before.bytesWritten }
        }
        guard compared > 0 else { return nil }
        let readRate = Double(read) / seconds
        let writeRate = Double(written) / seconds
        guard readRate <= ceilingBytesPerSecond, writeRate <= ceilingBytesPerSecond else { return nil }
        return (readRate, writeRate)
    }
}

// MARK: - Swap

/// What is in use as swap. Each figure is nil when the system did not report it.
public struct SwapUsage: Sendable, Equatable {
    public var usedBytes: UInt64?
    /// Space currently set aside for swap (the swap files' combined length).
    public var allocatedBytes: UInt64?
    public var freeBytes: UInt64?
    public var isEncrypted: Bool?
    /// Swap files found on disk.
    public var fileCount: Int?
    /// Their combined space on disk (allocated blocks, not just length).
    public var bytesOnDisk: UInt64?

    public init(usedBytes: UInt64? = nil, allocatedBytes: UInt64? = nil, freeBytes: UInt64? = nil, isEncrypted: Bool? = nil, fileCount: Int? = nil, bytesOnDisk: UInt64? = nil) {
        self.usedBytes = usedBytes
        self.allocatedBytes = allocatedBytes
        self.freeBytes = freeBytes
        self.isEncrypted = isEncrypted
        self.fileCount = fileCount
        self.bytesOnDisk = bytesOnDisk
    }
}

public enum SwapReader {
    /// Where macOS keeps its swap files.
    public static let swapDirectory = "/System/Volumes/VM"

    public static func read(swapDirectory: String = SwapReader.swapDirectory) -> SwapUsage {
        var usage = SwapUsage()
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.stride
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            usage.usedBytes = swap.xsu_used
            usage.allocatedBytes = swap.xsu_total
            usage.freeBytes = swap.xsu_avail
            usage.isEncrypted = swap.xsu_encrypted != 0
        }
        if let files = swapFiles(in: swapDirectory) {
            usage.fileCount = files.count
            usage.bytesOnDisk = files.reduce(0) { $0 + $1 }
        }
        return usage
    }

    /// The space on disk of each `swapfileN` in the folder, or nil when it cannot be listed.
    /// Listing and `lstat` need no special rights even though the files themselves are root's.
    public static func swapFiles(in directory: String) -> [UInt64]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
        var sizes: [UInt64] = []
        for name in names where isSwapFileName(name) {
            var info = stat()
            guard lstat(directory + "/" + name, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            sizes.append(UInt64(max(0, info.st_blocks)) * 512)
        }
        return sizes
    }

    /// "swapfile0", "swapfile12". Not "sleepimage" or anything else in the folder.
    public static func isSwapFileName(_ name: String) -> Bool {
        guard name.hasPrefix("swapfile") else { return false }
        let rest = name.dropFirst("swapfile".count)
        return !rest.isEmpty && rest.allSatisfy(\.isASCIIDigit)
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

// MARK: - I/O registry

enum DiskRegistry {
    /// `Bytes (Read)` and `Bytes (Write)` of every block storage driver that sits on a real drive,
    /// keyed by the driver's registry id (stable while the drive stays attached).
    static func driveCounters() -> [UInt64: DriveCounters] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else {
            return [:]
        }
        defer { IOObjectRelease(iterator) }

        var result: [UInt64: DriveCounters] = [:]
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard !isVirtual(service),
                  let stats = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                  let read = (stats["Bytes (Read)"] as? NSNumber)?.uint64Value,
                  let written = (stats["Bytes (Write)"] as? NSNumber)?.uint64Value else { continue }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { continue }
            result[id] = DriveCounters(bytesRead: read, bytesWritten: written)
        }
        return result
    }

    /// Whether the volume mounted here lives in a disk image.
    static func isDiskImage(mountPath: String) -> Bool {
        var info = statfs()
        guard statfs(mountPath, &info) == 0 else { return false }
        let from = withUnsafeBytes(of: info.f_mntfromname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard from.hasPrefix("/dev/") else { return false }
        let bsdName = String(from.dropFirst("/dev/".count))
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return false }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { return false }
        defer { IOObjectRelease(media) }
        return isVirtual(media)
    }

    /// Disk images describe themselves as a "Virtual Interface" backed by a "File". The nearest
    /// `Protocol Characteristics` up the tree belongs to the device the storage really sits on.
    private static func isVirtual(_ entry: io_registry_entry_t) -> Bool {
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        guard let traits = IORegistryEntrySearchCFProperty(entry, kIOServicePlane, "Protocol Characteristics" as CFString, kCFAllocatorDefault, options) as? [String: Any] else {
            return false
        }
        return isVirtual(interconnect: traits["Physical Interconnect"] as? String, location: traits["Physical Interconnect Location"] as? String)
    }

    /// A drive backed by a file (a disk image) or by nothing physical. A virtual machine's own
    /// disk reports itself as internal and still counts as a drive.
    static func isVirtual(interconnect: String?, location: String?) -> Bool {
        if location == "File" { return true }
        return interconnect == "Virtual Interface" && location != "Internal" && location != "External"
    }
}
