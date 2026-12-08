import Foundation

private final class PhoneRouteDisk: InboxPersistence {
    var bytes: Data?
    var rejectWrites = false
    init(_ bytes: Data? = nil) { self.bytes = bytes }
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@main
private enum DirectPhoneRouteChecks {
    static func main() throws {
        let first = try profile(account: "wxid_fixture", short: "8.8.8.8:80", device: 4)
        let refreshed = try profile(account: "wxid_fixture", short: "1.1.1.1:80", device: 4)
        let other = try profile(account: "wxid_other", short: "1.1.1.1:80", device: 4)
        let vpn = try profile(account: "wxid_fixture", short: "198.18.0.7:80", device: 4)
        let privateRoute = try profile(account: "wxid_fixture", short: "10.0.0.8:80", device: 4)
        let originalRoute = try DirectPhoneRoute(stored: first.data)
        let vpnUpdate = try originalRoute.updating(vpn)
        let privateUpdate = try originalRoute.updating(privateRoute)
        precondition(vpnUpdate.vaultBinding.data == first.data && privateUpdate.vaultBinding.data == first.data)
        let wrongDevice = try profile(account: "wxid_fixture", short: "1.1.1.1:80", device: 5)
        let original = try DirectPhoneRoute(stored: first.data)
        precondition(original.active == first && original.vaultBinding.data == first.data)
        let changed = try original.updating(refreshed)
        precondition(changed.active == refreshed && changed.vaultBinding.data == first.data)
        let reopened = try DirectPhoneRoute(stored: changed.encoded())
        precondition(reopened == changed)
        precondition((try? reopened.updating(other)) == nil && (try? reopened.updating(wrongDevice)) == nil)
        let spoofed = try JSONSerialization.data(withJSONObject: [
            "version": 1, "active": other.data.base64EncodedString(),
            "vaultBinding": first.data.base64EncodedString()
        ])
        precondition((try? DirectPhoneRoute(stored: spoofed)) == nil)
        try catalogueChecks(original: original, refreshed: changed, other: .init(new: other))
        print("Phone route checks passed: local aliases, legacy migration, selection, exact vault binding and scoped removal.")
    }

    private static func catalogueChecks(original: DirectPhoneRoute, refreshed: DirectPhoneRoute,
                                        other: DirectPhoneRoute) throws {
        let a = original.active.account, b = other.active.account
        let disk = PhoneRouteDisk(original.active.data)
        let legacy = try DirectPhoneRoutes.load(from: disk)
        let wrapped = try DirectPhoneRoutes(stored: refreshed.encoded())
        precondition(legacy.accounts == [a] && legacy.active == original)
        precondition(wrapped.accounts == [a] && wrapped.active == refreshed)
        precondition(disk.bytes == original.active.data) // Legacy inspection is read-only.
        precondition((try? legacy.adding(original, expected: original)) == nil)
        let sameID = try profile(account: a.uppercased(), short: "1.1.1.1:80", device: 6)
        do {
            _ = try legacy.adding(.init(new: sameID), expected: original)
            preconditionFailure("scan-to-add cannot replace an existing account")
        } catch DirectPhoneProfile.Issue.existingAccount {
            precondition(disk.bytes == original.active.data)
        }
        precondition((try? legacy.adding(other, expected: nil)) == nil)

        let two = try legacy.adding(other, expected: original)
        try two.save(to: disk, replacing: legacy)
        let beforeNames = try DirectPhoneRoutes.load(from: disk)
        let entryA = DirectPhoneAccountEntry(id: a, alias: nil)
        let entryB = DirectPhoneAccountEntry(id: b, alias: nil)
        precondition(beforeNames.entries == [entryA, entryB])
        precondition((try? beforeNames.renaming(.init(id: a.uppercased(), alias: nil), to: "不匹配")) == nil)
        precondition((try? beforeNames.renaming(entryA, to: "a\nb")) == nil)
        precondition((try? beforeNames.renaming(entryA, to: "a\u{202e}b")) == nil)
        precondition((try? beforeNames.renaming(entryA, to: String(repeating: "中", count: 33))) == nil)
        let withA = try beforeNames.renaming(entryA, to: "  工作号 🌿  ")
        precondition(withA.routes == beforeNames.routes && withA.selectedAccount == b)
        precondition((try? withA.renaming(entryA, to: "过期修改")) == nil)
        let withBoth = try withA.renaming(entryB, to: "个人号")
        try withBoth.save(to: disk, replacing: beforeNames)
        let reopened = try DirectPhoneRoutes.load(from: disk)
        precondition(reopened.entries.map(\.title) == ["工作号 🌿", "个人号"])
        let labelRemoved = try reopened.renaming(reopened.entries[1], to: "   ")
        precondition(labelRemoved.entries[1] == entryB && labelRemoved.routes == reopened.routes)
        precondition(reopened.accounts == [a, b] && reopened.selectedAccount == b && reopened.active == other)
        precondition((try? reopened.selecting(a, expected: original)) == nil)
        precondition((try? reopened.selecting(a.uppercased(), expected: other)) == nil)
        precondition((try? reopened.removing(expected: original)) == nil)
        precondition((try? reopened.replacing(refreshed, expected: other)) == nil)

        let back = try reopened.selecting(a, expected: other)
        precondition(back.active == original && back.active?.vaultBinding.data == original.active.data)
        // A stale proposed write or I/O error must not move the active account.
        precondition((try? back.save(to: disk, replacing: legacy)) == nil)
        disk.rejectWrites = true
        precondition((try? back.save(to: disk, replacing: reopened)) == nil)
        let afterFailure = try DirectPhoneRoutes.load(from: disk)
        precondition(afterFailure == reopened)
        disk.rejectWrites = false
        try back.save(to: disk, replacing: reopened)

        let updated = try back.replacing(refreshed, expected: original)
        try updated.save(to: disk, replacing: back)
        let final = try DirectPhoneRoutes.load(from: disk)
        precondition(final.active?.active == refreshed.active && final.active?.vaultBinding == original.vaultBinding)
        precondition(final.aliases[a] == "工作号 🌿" && final.aliases[b] == "个人号")
        precondition(final.routes.last == other && final.routes.count == 2)
        let remaining = try final.removing(expected: refreshed)
        try remaining.save(to: disk, replacing: final)
        precondition(remaining.accounts == [b] && remaining.active == other)
        precondition(remaining.aliases == [b: "个人号"])
        let empty = try remaining.removing(expected: other)
        try empty.save(to: disk, replacing: remaining)
        let emptyOnDisk = try DirectPhoneRoutes.load(from: disk)
        precondition(emptyOnDisk.accounts.isEmpty && emptyOnDisk.selectedAccount == nil)
        let addAgain = try emptyOnDisk.adding(other, expected: nil)
        precondition(addAgain.active == other)

        func raw(_ selected: String?, _ routes: [DirectPhoneRoute]) throws -> Data {
            var doc: [String: Any] = ["version": 2,
                                      "routes": try routes.map { try $0.encoded().base64EncodedString() }]
            if let selected { doc["selectedAccount"] = selected }
            return try JSONSerialization.data(withJSONObject: doc)
        }
        let duplicate = try raw(a, [original, refreshed])
        let missingSelection = try raw(nil, [original])
        let invalidSelection = try raw(b, [original])
        precondition((try? DirectPhoneRoutes(stored: duplicate)) == nil)
        precondition((try? DirectPhoneRoutes(stored: missingSelection)) == nil)
        precondition((try? DirectPhoneRoutes(stored: invalidSelection)) == nil)
        let corruptDisk = PhoneRouteDisk(invalidSelection)
        precondition((try? addAgain.save(to: corruptDisk, replacing: empty)) == nil)
        precondition(corruptDisk.bytes == invalidSelection)

        var full = empty
        for i in 0..<DirectPhoneRoutes.maxAccounts {
            let route = try profile(account: "wxid_fixture_\(i)", short: "1.1.1.1:80", device: UInt8(i + 10))
            full = try full.adding(.init(new: route), expected: full.active)
        }
        precondition(full.accounts.count == DirectPhoneRoutes.maxAccounts)
        precondition((try? full.adding(other, expected: full.active)) == nil)
    }

    private static func profile(account: String, short: String, device: UInt8) throws -> DirectPhoneProfile {
        let data = try JSONSerialization.data(withJSONObject: [
            "account": account, "label": "XiaoeMei", "shortHost": "short.weixin.qq.com", "longHost": "long.weixin.qq.com",
            "device": ["device_id": Array(repeating: device, count: 16),
                       "device_type": "UnifiedPCLinux x86_64", "client_version": -227271398],
            "endpoints": [["host": "short.weixin.qq.com", "address": short],
                          ["host": "long.weixin.qq.com", "address": "8.8.4.4:80"]]
        ])
        guard let result = DirectPhoneProfile(data) else { preconditionFailure("Invalid route test fixture") }
        return result
    }
}
