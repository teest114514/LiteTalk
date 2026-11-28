import Darwin
import Foundation
#if os(iOS)
import MetricKit
#endif

/// One period of app-local logical writes measured by iOS. It is not a
/// process-lifetime total, physical SSD writes, or a live reading.
struct LocalDiskWriteInterval: Sendable, Equatable {
    let start: Date
    let end: Date
    let bytes: UInt64

    init?(start: Date, end: Date, logicalBytes: Double, now: Date) {
        guard start.timeIntervalSinceReferenceDate.isFinite,
              end.timeIntervalSinceReferenceDate.isFinite, start < end, end <= now,
              let bytes = UInt64(exactly: logicalBytes) else { return nil }
        self.start = start
        self.end = end
        self.bytes = bytes
    }

    static func latest(_ first: Self?, _ second: Self) -> Self {
        guard let first else { return second }
        return first.end < second.end || (first.end == second.end && first.start < second.start) ? second : first
    }
}

#if os(iOS)
/// MetricKit delivers periodic reports while the app is running. Keep only
/// the most recent app-wide write interval in memory, never a full payload.
final class LocalDiskWriteReports: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared: LocalDiskWriteReports = {
        let monitor = LocalDiskWriteReports()
        MXMetricManager.shared.add(monitor)
        return monitor
    }()
    private let lock = NSLock()
    private var latest: LocalDiskWriteInterval?

    func sample() -> LocalDiskWriteInterval? { lock.withLock { latest } }

    func didReceive(_ payloads: [MXMetricPayload]) {
        let now = Date.now
        for payload in payloads {
            guard let writes = payload.diskIOMetrics?.cumulativeLogicalWrites,
                  let interval = LocalDiskWriteInterval(start: payload.timeStampBegin, end: payload.timeStampEnd,
                      logicalBytes: writes.converted(to: .bytes).value, now: now) else { continue }
            lock.withLock { latest = LocalDiskWriteInterval.latest(latest, interval) }
        }
    }
}
#endif

/// Read only this process. No account files, system-wide process enumeration,
/// identifiers, or retained diagnostic history are needed.
struct LocalPerformanceSample {
    let uptime: TimeInterval
    let cpuSeconds: TimeInterval?
    let residentBytes: UInt64?
    let footprintBytes: UInt64?

    static func read() -> Self {
        let uptime = ProcessInfo.processInfo.systemUptime
        var usage = rusage()
        let cpu = getrusage(RUSAGE_SELF, &usage) == 0
            ? seconds(usage.ru_utime) + seconds(usage.ru_stime) : nil

        var vm = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.stride
        var words = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &words)
            }
        }
        // Fields that an older kernel doesn't return are still zero.
        return Self(uptime: uptime, cpuSeconds: cpu,
                    residentBytes: status == KERN_SUCCESS && vm.resident_size > 0 ? vm.resident_size : nil,
                    footprintBytes: status == KERN_SUCCESS && vm.phys_footprint > 0 ? vm.phys_footprint : nil)
    }

    /// One fully used core is 1.0; multiple threads can legitimately exceed it.
    func cpuUsage(since previous: Self) -> Double? {
        guard let cpuSeconds, let prior = previous.cpuSeconds, prior >= 0, cpuSeconds >= prior else { return nil }
        let span = uptime - previous.uptime
        guard span.isFinite, span > 0 else { return nil }
        let usage = (cpuSeconds - prior) / span
        return usage.isFinite ? usage : nil
    }

    private static func seconds(_ value: timeval) -> TimeInterval {
        Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000
    }
}

/// Counts known sandbox files without opening their contents or following links.
/// Block allocation is not an estimate of the space that deletion would free.
struct LocalStorageFootprint: Equatable, Sendable {
    private(set) var logicalBytes: Int64 = 0
    private(set) var allocatedBytes: Int64 = 0
    private(set) var fileCount = 0
    private(set) var partial = false

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private static func metadata(at url: URL) -> Result<stat, POSIXError> {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return .failure(POSIXError(.EINVAL)) }
            var info = stat()
            if Darwin.lstat(path, &info) == 0 { return .success(info) }
            return .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        }
    }

    static func read(at root: URL, directory: Bool = true, maxEntries: Int = 12_000,
                     timeLimit: Duration = .milliseconds(350)) -> Self? {
        guard root.isFileURL else { return nil }
        var totals = Self()
        let info: stat
        switch metadata(at: root) {
        case .success(let value): info = value
        case .failure(let error): return error.code == .ENOENT ? totals : nil
        }
        guard (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG) else { return nil }
        if !directory {
            totals.add(info)
            return totals
        }

        let fd = root.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return errno == ENOENT ? totals : nil }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            Darwin.close(fd)
            return nil
        }
        var scan = DirectoryScan(device: opened.st_dev, deadline: ContinuousClock.now + timeLimit, limit: maxEntries)
        scan.walk(fd, depth: 0)
        return scan.totals
    }

    private struct DirectoryScan {
        let device: dev_t
        let deadline: ContinuousClock.Instant
        let limit: Int
        var totals = LocalStorageFootprint()
        private var walked = 0
        private var seen: Set<FileIdentity> = []

        init(device: dev_t, deadline: ContinuousClock.Instant, limit: Int) {
            self.device = device
            self.deadline = deadline
            self.limit = limit
        }

        // fdopendir owns the descriptor after success. Child lookups are relative
        // to that descriptor; a renamed or replaced path cannot redirect them.
        mutating func walk(_ fd: Int32, depth: Int) {
            guard let directory = fdopendir(fd) else {
                Darwin.close(fd)
                totals.partial = true
                return
            }
            defer { closedir(directory) }
            while true {
                if Task.isCancelled || ContinuousClock.now >= deadline {
                    totals.partial = true
                    return
                }
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { totals.partial = true }
                    return
                }
                let shouldContinue = withUnsafePointer(to: &entry.pointee.d_name) { field in
                    visit(UnsafeRawPointer(field).assumingMemoryBound(to: CChar.self), in: fd, depth: depth)
                }
                if !shouldContinue { return }
            }
        }

        private mutating func visit(_ name: UnsafePointer<CChar>, in fd: Int32, depth: Int) -> Bool {
            // The only special entries are the current and parent directories.
            if name[0] == 46 && (name[1] == 0 || (name[1] == 46 && name[2] == 0)) { return true }
            guard walked < limit else { totals.partial = true; return false }
            walked += 1
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { totals.partial = true }
                return true
            }
            let mode = info.st_mode & S_IFMT
            guard mode != S_IFLNK else { return true }
            guard info.st_dev == device else { totals.partial = true; return true }
            if mode == S_IFDIR {
                guard depth < 16 else { totals.partial = true; return true }
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else {
                    if errno != ENOENT { totals.partial = true }
                    return true
                }
                var opened = stat()
                guard fstat(child, &opened) == 0, opened.st_dev == device, opened.st_ino == info.st_ino else {
                    Darwin.close(child)
                    totals.partial = true
                    return true
                }
                walk(child, depth: depth + 1)
            } else if mode == S_IFREG {
                if info.st_nlink > 1 && !seen.insert(.init(device: info.st_dev, inode: info.st_ino)).inserted {
                    return true
                }
                totals.add(info)
            }
            return true
        }
    }

    mutating func merge(_ next: Self?) {
        guard let next else { partial = true; return }
        let (logical, logicalOverflow) = logicalBytes.addingReportingOverflow(next.logicalBytes)
        let (allocated, allocatedOverflow) = allocatedBytes.addingReportingOverflow(next.allocatedBytes)
        let (count, countOverflow) = fileCount.addingReportingOverflow(next.fileCount)
        logicalBytes = logicalOverflow ? .max : logical
        allocatedBytes = allocatedOverflow ? .max : allocated
        fileCount = countOverflow ? .max : count
        partial = partial || next.partial || logicalOverflow || allocatedOverflow || countOverflow
    }

    private mutating func add(_ info: stat) {
        let (bytes, overflow) = Int64(info.st_blocks).multipliedReportingOverflow(by: 512)
        guard info.st_size >= 0, bytes >= 0, !overflow else { partial = true; return }
        merge(.init(logicalBytes: info.st_size, allocatedBytes: bytes, fileCount: 1))
    }
}
