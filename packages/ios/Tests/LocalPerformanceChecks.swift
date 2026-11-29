import Darwin
import Foundation

@main
private enum LocalPerformanceChecks {
    static func main() throws {
        try checkStorage()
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
