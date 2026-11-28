import Foundation

/// Rust determines validity; this mirrors its remaining time with a monotonic
/// clock so a wall-clock change cannot prolong a displayed QR or approval.
struct NativePairingWindow {
    enum Stage: Int { case waiting, scanned, approved }
    enum Step: Equatable { case wait(ContinuousClock.Instant), poll, expire }

    static let maxRenewals = 3
    let id = UUID()
    let generation: Int
    let renewalsRemaining: Int
    private var expiryPollStarted = false
    private var scanUntil: ContinuousClock.Instant
    private var approvalUntil: ContinuousClock.Instant
    private(set) var stage: Stage = .waiting
    private(set) var transientFailures = 0
    private var nextPoll: ContinuousClock.Instant

    init?(scan: Int?, approval: Int?, renewals: Int = 0, now: ContinuousClock.Instant = .now) {
        self.init(scan: scan, approval: approval, renewals: renewals, generation: 0, now: now)
    }

    init?(deviceApproval: Int?, now: ContinuousClock.Instant = .now) {
        guard let deviceApproval, (1...900).contains(deviceApproval) else { return nil }
        self.init(scan: min(240, deviceApproval), approval: deviceApproval, renewals: 0, now: now)
        self.stage = .scanned
    }

    private init?(scan: Int?, approval: Int?, renewals: Int, generation: Int, now: ContinuousClock.Instant) {
        guard let scan, let approval, (1...240).contains(scan), (scan...900).contains(approval),
              (0...Self.maxRenewals).contains(generation), (0...(Self.maxRenewals - generation)).contains(renewals)
        else { return nil }
        self.generation = generation
        self.renewalsRemaining = renewals
        scanUntil = now + .seconds(scan)
        approvalUntil = now + .seconds(approval)
        nextPoll = now + .seconds(2)
    }

    var deadline: ContinuousClock.Instant { stage == .waiting ? scanUntil : approvalUntil }

    func pollingID(whileActive active: Bool) -> UUID? { active ? id : nil }

    /// Retain the in-memory challenge across scene suspension, without
    /// extending its deadlines. Do not retain a LAN responder this way.
    func canPauseForSceneSuspension(startedOnPhone: Bool, unlocked: Bool, allowsLAN: Bool) -> Bool {
        startedOnPhone && unlocked && !allowsLAN
    }

    private var canCheckExpiry: Bool {
        stage == .waiting && renewalsRemaining > 0 && !expiryPollStarted && transientFailures == 0
    }

    /// Only a newly issued challenge can reset the scan deadline. A late
    /// observation may never rotate a scanned or approved challenge.
    func renewed(scan: Int?, approval: Int?, remaining: Int?, now: ContinuousClock.Instant = .now) -> Self? {
        guard stage == .waiting, transientFailures == 0, renewalsRemaining > 0,
              let remaining, remaining == renewalsRemaining - 1 else { return nil }
        return .init(scan: scan, approval: approval, renewals: remaining, generation: generation + 1, now: now)
    }


    func secondsLeft(at now: ContinuousClock.Instant = .now) -> Int {
        guard deadline > now else { return 0 }
        let span = now.duration(to: deadline).components
        return Int(span.seconds) + (span.attoseconds == 0 ? 0 : 1)
    }

    func step(at now: ContinuousClock.Instant, checking: Bool) -> Step {
        // An in-flight check can still report a valid scan just as the QR
        // image stops being usable. Wait for that bounded request to settle.
        if checking { return .wait(now + .milliseconds(200)) }
        if now >= deadline { return canCheckExpiry ? .poll : .expire }
        if stage == .approved { return .wait(deadline) }
        return now < nextPoll ? .wait(min(nextPoll, deadline)) : .poll
    }

    mutating func startPoll(at now: ContinuousClock.Instant) -> Bool {
        guard step(at: now, checking: false) == .poll else { return false }
        if now >= deadline { expiryPollStarted = true }
        return true
    }

    mutating func observe(_ state: Stage, remaining: Int?, at now: ContinuousClock.Instant) -> Bool {
        let minimum = state == .waiting && renewalsRemaining > 0 && !expiryPollStarted ? 0 : 1
        guard let remaining, (minimum...(state == .waiting ? 240 : 900)).contains(remaining),
              state.rawValue >= stage.rawValue else { return false }
        let estimate = now + .seconds(remaining)
        if state == .waiting { scanUntil = min(scanUntil, estimate) }
        else { approvalUntil = min(approvalUntil, estimate) }
        stage = state
        transientFailures = 0
        nextPoll = now + .seconds(2)
        return now < deadline || canCheckExpiry
    }

    mutating func transportFailed(at now: ContinuousClock.Instant) {
        transientFailures = min(transientFailures + 1, 3)
        nextPoll = now + .seconds([2, 4, 8][transientFailures - 1])
    }
}

struct NativePairingLAN: Equatable {
    let local: String
    let scanner: String
    private let mask: UInt32

    init?(local: String, scanner: String, mask: UInt32) {
        guard let a = Self.privateAddress(local), let b = Self.privateAddress(scanner), a != b,
              mask != 0 else { return nil }
        let hosts = ~mask
        guard hosts >= 3, hosts & (hosts &+ 1) == 0, a & mask == b & mask,
              (a & hosts) != 0, (a & hosts) != hosts, (b & hosts) != 0, (b & hosts) != hosts
        else { return nil }
        self.local = local
        self.scanner = scanner
        self.mask = mask
    }

    private static func privateAddress(_ raw: String) -> UInt32? {
        let items = raw.split(separator: ".", omittingEmptySubsequences: false)
        let octets = items.compactMap { UInt8($0) }
        guard items.count == 4, octets.count == 4,
              octets.map(String.init).joined(separator: ".") == raw else { return nil }
        guard octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) ||
            (octets[0] == 192 && octets[1] == 168) else { return nil }
        return octets.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    #if os(iOS)
    static func current(scanner: String) -> Self? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let item = cursor {
            let entry = item.pointee
            cursor = entry.ifa_next
            guard let name = entry.ifa_name, String(cString: name) == "en0",
                  entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let netmask = entry.ifa_netmask, netmask.pointee.sa_family == UInt8(AF_INET) else { continue }
            let raw = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            let bits = UnsafeRawPointer(netmask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            let local = UInt32(bigEndian: raw)
            let text = [24, 16, 8, 0].map { String((local >> $0) & 255) }.joined(separator: ".")
            if let approved = Self(local: text, scanner: scanner, mask: UInt32(bigEndian: bits)) { return approved }
        }
        return nil
    }

    var isOnCurrentWiFi: Bool { Self.current(scanner: scanner) == self }
    #endif
}

#if os(iOS)
import Darwin
#endif
