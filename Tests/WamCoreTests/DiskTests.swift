import Foundation
import Testing
@testable import WamCore

private let gb: UInt64 = 1_000_000_000

/// A clock the test moves by hand.
private final class FakeClock: @unchecked Sendable {
    var now: TimeInterval = 1000
    func advance(_ seconds: TimeInterval) { now += seconds }
}

private func counters(_ pairs: [UInt64: (UInt64, UInt64)]) -> [UInt64: DriveCounters] {
    pairs.mapValues { DriveCounters(bytesRead: $0.0, bytesWritten: $0.1) }
}

@Suite struct DiskIOTests {
    @Test func firstSampleHasTotalsButNoRate() {
        let clock = FakeClock()
        let sampler = DiskIOSampler(clock: { clock.now })
        let first = sampler.sample(counters: counters([1: (500, 200), 2: (100, 50)]))
        #expect(first?.readPerSecond == nil)
        #expect(first?.writePerSecond == nil)
        #expect(first?.totalRead == 600)
        #expect(first?.totalWritten == 250)
        #expect(first?.driveCount == 2)
    }

    @Test func rateIsDifferenceOverTimeSummedOverDrives() {
        let clock = FakeClock()
        let sampler = DiskIOSampler(clock: { clock.now })
        _ = sampler.sample(counters: counters([1: (1000, 1000), 2: (0, 0)]))
        clock.advance(2)
        let next = sampler.sample(counters: counters([1: (5000, 3000), 2: (2000, 1000)]))
        #expect(next?.readPerSecond == 3000)
        #expect(next?.writePerSecond == 1500)
    }

    @Test func nothingToReadGivesNil() {
        let sampler = DiskIOSampler(clock: { 0 })
        #expect(sampler.sample(counters: [:]) == nil)
    }

    @Test func resetCounterNeverGoesNegative() {
        let rates = DiskIOSampler.rates(
            previous: counters([1: (10 * gb, 10 * gb), 2: (100, 100)]),
            current: counters([1: (5, 7), 2: (1100, 600)]),
            seconds: 1
        )
        #expect(rates?.read == 1000)
        #expect(rates?.write == 500)
    }

    @Test func drivesThatAppearOrVanishAddNothing() {
        // Drive 2 vanished and drive 3 is new with a large lifetime count.
        let rates = DiskIOSampler.rates(
            previous: counters([1: (0, 0), 2: (50, 50)]),
            current: counters([1: (400, 200), 3: (900 * gb, 900 * gb)]),
            seconds: 1
        )
        #expect(rates?.read == 400)
        #expect(rates?.write == 200)
        #expect(DiskIOSampler.rates(previous: counters([1: (0, 0)]), current: counters([2: (5, 5)]), seconds: 1) == nil)
    }

    @Test func unusableIntervalOrAbsurdRateGivesNil() {
        let before = counters([1: (0, 0)])
        #expect(DiskIOSampler.rates(previous: before, current: counters([1: (10, 10)]), seconds: 0) == nil)
        #expect(DiskIOSampler.rates(previous: before, current: counters([1: (10, 10)]), seconds: -1) == nil)
        #expect(DiskIOSampler.rates(previous: before, current: counters([1: (10, 10)]), seconds: .nan) == nil)
        #expect(DiskIOSampler.rates(previous: before, current: counters([1: (UInt64.max / 2, 0)]), seconds: 1) == nil)
    }

    @Test func clockGoingBackwardsGivesNoRate() {
        let clock = FakeClock()
        let sampler = DiskIOSampler(clock: { clock.now })
        _ = sampler.sample(counters: counters([1: (0, 0)]))
        clock.advance(-5)
        let next = sampler.sample(counters: counters([1: (100, 100)]))
        #expect(next?.readPerSecond == nil)
        #expect(next?.totalRead == 100)
    }

    @Test func liveSamplerNeverReportsNegativeRates() {
        // Runs on any Mac; a machine with no readable drive returns nil, which is fine.
        let sampler = DiskIOSampler()
        _ = sampler.sample()
        Thread.sleep(forTimeInterval: 0.1)
        if let sample = sampler.sample() {
            #expect((sample.readPerSecond ?? 0) >= 0)
            #expect((sample.writePerSecond ?? 0) >= 0)
            #expect(sample.driveCount > 0)
        }
    }

    @Test func diskImagesAreVirtualButVirtualMachineDisksAreNot() {
        #expect(DiskRegistry.isVirtual(interconnect: "Virtual Interface", location: "File"))
        #expect(DiskRegistry.isVirtual(interconnect: "Virtual Interface", location: nil))
        #expect(!DiskRegistry.isVirtual(interconnect: "Virtual Interface", location: "Internal"))
        #expect(!DiskRegistry.isVirtual(interconnect: "Apple Fabric", location: "Internal"))
        #expect(!DiskRegistry.isVirtual(interconnect: "USB", location: "External"))
        #expect(!DiskRegistry.isVirtual(interconnect: nil, location: nil))
    }
}

@Suite struct VolumeTests {
    @Test func listingRule() {
        func list(_ path: String, local: Bool? = true, browsable: Bool? = true, image: Bool = false, images: Bool = false) -> Bool {
            VolumeReader.shouldList(mountPath: path, isLocal: local, isBrowsable: browsable, isDiskImage: image, includeDiskImages: images)
        }
        #expect(list("/"))
        #expect(list("/Volumes/External"))
        #expect(!list("/Volumes/Share", local: false))
        #expect(!list("/Volumes/Unknown", local: nil))
        #expect(!list("/Volumes/Recovery", browsable: false))
        #expect(!list("/System/Volumes/Data"))
        #expect(!list("/System/Volumes/VM"))
        #expect(!list("/dev"))
        #expect(!list("/Volumes/Installer", image: true))
        #expect(list("/Volumes/Installer", image: true, images: true))
    }

    @Test func startupDiskComesFirstThenByName() {
        let sorted = VolumeReader.sorted([
            DiskVolume(name: "b drive", mountPath: "/Volumes/b"),
            DiskVolume(name: "Startup", mountPath: "/", isStartup: true),
            DiskVolume(name: "A drive", mountPath: "/Volumes/a"),
        ])
        #expect(sorted.map(\.mountPath) == ["/", "/Volumes/a", "/Volumes/b"])
    }

    @Test func purgeableAndUsedFigures() {
        let volume = DiskVolume(name: "Disk", mountPath: "/", totalBytes: 500 * gb, availableBytes: 120 * gb, freeBytes: 100 * gb)
        #expect(volume.purgeableBytes == 20 * gb)
        #expect(volume.usedBytes == 380 * gb)
        #expect(volume.usedFraction == 0.76)

        let unknown = DiskVolume(name: "Disk", mountPath: "/Volumes/x")
        #expect(unknown.purgeableBytes == nil)
        #expect(unknown.usedBytes == nil)
        #expect(unknown.usedFraction == nil)
    }

    @Test func liveStartupDiskIsListedFirst() throws {
        let volumes = VolumeReader.volumes()
        let first = try #require(volumes.first)
        #expect(first.isStartup)
        #expect(first.mountPath == "/")
        #expect((first.totalBytes ?? 0) > 0)
        #expect((first.availableBytes ?? 0) >= (first.freeBytes ?? 0))
        #expect(!volumes.contains { $0.mountPath.hasPrefix("/System/Volumes/") })
    }
}

@Suite struct SwapTests {
    @Test func swapFileNames() {
        #expect(SwapReader.isSwapFileName("swapfile0"))
        #expect(SwapReader.isSwapFileName("swapfile12"))
        #expect(!SwapReader.isSwapFileName("swapfile"))
        #expect(!SwapReader.isSwapFileName("swapfile1.bak"))
        #expect(!SwapReader.isSwapFileName("sleepimage"))
    }

    @Test func swapFilesAreCountedBySpaceOnDisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WamSwapTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try Data(count: 64 * 1024).write(to: folder.appendingPathComponent("swapfile0"))
        try Data(count: 64 * 1024).write(to: folder.appendingPathComponent("swapfile1"))
        try Data(count: 64 * 1024).write(to: folder.appendingPathComponent("sleepimage"))
        // A sparse file: long, but holding almost nothing on disk.
        let sparse = folder.appendingPathComponent("swapfile2")
        FileManager.default.createFile(atPath: sparse.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 1 << 30)
        try handle.close()

        let sizes = try #require(SwapReader.swapFiles(in: folder.path))
        #expect(sizes.count == 3)
        let total = sizes.reduce(0, +)
        #expect(total >= 128 * 1024)
        #expect(total < 1 << 30)
    }

    @Test func missingFolderGivesNil() {
        #expect(SwapReader.swapFiles(in: "/nonexistent-\(UUID().uuidString)") == nil)
        let usage = SwapReader.read(swapDirectory: "/nonexistent-\(UUID().uuidString)")
        #expect(usage.fileCount == nil)
        #expect(usage.bytesOnDisk == nil)
    }

    @Test func liveSwapFiguresAddUp() {
        let usage = SwapReader.read()
        if let used = usage.usedBytes, let allocated = usage.allocatedBytes, let free = usage.freeBytes {
            #expect(used <= allocated)
            #expect(used + free == allocated)
        }
    }
}
