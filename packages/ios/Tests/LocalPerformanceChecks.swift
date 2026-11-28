import Darwin
import Foundation

@main
private enum LocalPerformanceChecks {
    static func main() throws {
        if CommandLine.arguments.contains("--disk-writes-only") {
            let start = Date(timeIntervalSinceReferenceDate: 100)
            let end = start.addingTimeInterval(10)
            let now = end.addingTimeInterval(1)
            func report(_ value: Double) -> LocalDiskWriteInterval? {
                .init(start: start, end: end, logicalBytes: value, now: now)
            }
            guard let earlier = report(1024), let zero = report(0),
                  let later = LocalDiskWriteInterval(start: start.addingTimeInterval(1), end: now,
                                                      logicalBytes: 12, now: now) else { preconditionFailure() }
            precondition(earlier.bytes == 1024 && zero.bytes == 0)
            precondition(LocalDiskWriteInterval.latest(nil, zero) == zero)
            precondition(LocalDiskWriteInterval.latest(earlier, later) == later)
            precondition(LocalDiskWriteInterval.latest(later, earlier) == later)
            for value in [-1, .nan, .infinity, .greatestFiniteMagnitude, 0.5] {
                precondition(report(value) == nil)
            }
            precondition(LocalDiskWriteInterval(start: end, end: start, logicalBytes: 0, now: now) == nil)
            precondition(LocalDiskWriteInterval(start: start, end: now.addingTimeInterval(1),
                                                logicalBytes: 0, now: now) == nil)
            print("Local disk write checks passed: logical bytes, zero versus unavailable, date range and invalid values.")
            return
        }
        if CommandLine.arguments.contains("--storage-only") {
            try checkStorage()
            return
        }
        func sample(at uptime: TimeInterval, cpu: TimeInterval?) -> LocalPerformanceSample {
            .init(uptime: uptime, cpuSeconds: cpu, residentBytes: nil, footprintBytes: nil)
        }
        let previous = sample(at: 5, cpu: 1)
        precondition(sample(at: 7, cpu: 2).cpuUsage(since: previous) == 0.5)
        precondition(sample(at: 7, cpu: 4).cpuUsage(since: previous) == 1.5)
        precondition(sample(at: 7, cpu: 1).cpuUsage(since: previous) == 0)
        precondition(sample(at: 5, cpu: 2).cpuUsage(since: previous) == nil)
        precondition(sample(at: 4, cpu: 2).cpuUsage(since: previous) == nil)
        precondition(sample(at: 7, cpu: 0.9).cpuUsage(since: previous) == nil)
        precondition(sample(at: 7, cpu: nil).cpuUsage(since: previous) == nil)
        precondition(sample(at: 7, cpu: .infinity).cpuUsage(since: previous) == nil)
        precondition(sample(at: 7, cpu: 2).cpuUsage(since: sample(at: .nan, cpu: 1)) == nil)

        let liveBefore = LocalPerformanceSample.read()
        Thread.sleep(forTimeInterval: 0.02)
        let liveAfter = LocalPerformanceSample.read()
        precondition(liveAfter.uptime > liveBefore.uptime)
        precondition(liveAfter.residentBytes.map { $0 > 0 } == true)
        precondition(liveAfter.footprintBytes.map { $0 > 0 } == true)
        precondition(liveAfter.cpuUsage(since: liveBefore).map { $0 >= 0 } == true)
        print("Local performance checks passed: self-only process sampling and finite CPU deltas.")
    }

    private static func checkStorage() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("xiaomei-footprint-" + UUID().uuidString)
        let owned = fixture.appendingPathComponent("owned")
        let sub = owned.appendingPathComponent("sub")
        let outside = fixture.appendingPathComponent("outside")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        let regular = owned.appendingPathComponent("tiny.dat")
        let sparse = sub.appendingPathComponent("sparse.dat")
        try Data([1, 2, 3]).write(to: regular)
        try Data([1]).write(to: sparse)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 4_194_304)
        try handle.close()
        try Data(count: 400).write(to: outside.appendingPathComponent("not-owned.dat"))
        try fm.linkItem(at: regular, to: sub.appendingPathComponent("hard-link.dat"))
        try fm.createSymbolicLink(at: owned.appendingPathComponent("external-folder"), withDestinationURL: outside)
        let leafLink = owned.appendingPathComponent("external-file")
        try fm.createSymbolicLink(at: leafLink, withDestinationURL: outside.appendingPathComponent("not-owned.dat"))
        let rootLink = fixture.appendingPathComponent("fake-root")
        try fm.createSymbolicLink(at: rootLink, withDestinationURL: owned)

        let single = LocalStorageFootprint.read(at: regular, directory: false)!
        precondition(single.logicalBytes == 3 && single.fileCount == 1 && !single.partial)
        var diskBytes: Int64 = 0
        for file in [regular, sparse] {
            var info = stat()
            precondition(file.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &info) } == 0)
            diskBytes += Int64(info.st_blocks) * 512
        }
        let scan = LocalStorageFootprint.read(at: owned)!
        precondition(scan.logicalBytes == 4_194_307 && scan.allocatedBytes == diskBytes && scan.fileCount == 2 && !scan.partial,
                     "Unexpected directory scan: \(scan); expected \(diskBytes) allocated bytes")
        precondition(LocalStorageFootprint.read(at: rootLink) == nil)
        precondition(LocalStorageFootprint.read(at: leafLink, directory: false) == nil)
        precondition(LocalStorageFootprint.read(at: fixture.appendingPathComponent("missing")) == .init())
        precondition(LocalStorageFootprint.read(at: owned, maxEntries: 1)?.partial == true)
        precondition(LocalStorageFootprint.read(at: owned, timeLimit: .zero)?.partial == true)
        print("Storage footprint checks passed: exact sizes, sparse files, unique inodes, missing paths, symlink exclusion and bounded scans.")
    }
}
