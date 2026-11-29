import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Account/thread binding is always derived from the active inbox, never from a file.
struct PrivateThread: Sendable {
    let account: String
    let peer: String

    var token: String {
        let context = (try? PrivateMessageCodec.encode([account, peer])) ?? Data()
        return SHA256.hash(data: context).map { String(format: "%02x", $0) }.joined()
    }
    var modeKey: String { "private-chat.mode." + token }
    private var destroyKey: String { "private-chat.destroying." + token }
    var destroyCutoff: TimeInterval? { UserDefaults.standard.object(forKey: destroyKey) as? Double }
    var enabled: Bool { destroyCutoff != nil || UserDefaults.standard.bool(forKey: modeKey) }
    func setEnabled(_ next: Bool) {
        guard destroyCutoff == nil else { return }
        UserDefaults.standard.set(next, forKey: modeKey)
    }

    func beginDestruction() -> TimeInterval {
        if let destroyCutoff { return destroyCutoff }
        let cutoff = Date.now.timeIntervalSince1970.rounded(.down)
        UserDefaults.standard.set(cutoff, forKey: destroyKey)
        return cutoff
    }

    func finishDestruction() throws {
        guard destroyCutoff != nil else { throw Issue.obsolete }
        try Self.removeIfPresent(try Self.directory("XMEPrivate-v1").appendingPathComponent(token, isDirectory: true))
        try Self.removeIfPresent(try Self.directory("XMEPrivatePlayback-v1", temporary: true).appendingPathComponent(token, isDirectory: true))
        UserDefaults.standard.removeObject(forKey: destroyKey)
        UserDefaults.standard.removeObject(forKey: modeKey)
    }

    func playbackDirectory() throws -> URL {
        let dir = try Self.directory("XMEPrivatePlayback-v1", temporary: true).appendingPathComponent(token, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: Self.attributes)
        return dir
    }

    private static func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    struct State: Codable {
        let local: PrivateMessageCodec.Card
        var remote: PrivateMessageCodec.Card?
        var offered = false
        var confirmed = false
        var pair: PrivateMessageCodec.Pair? {
            guard confirmed, let remote else { return nil }
            return try? .init(local: local, remote: remote)
        }
    }

    struct Record: Codable, Identifiable, Sendable {
        let id: UUID
        let date: Date
        let outgoing: Bool
        let digest: String
        let bytes: Int?
        let pairDigest: Data?
        var attachment: PrivateMessageCodec.AttachmentIdentity? {
            .init(filename: PrivateMessageCodec.filename(id), outgoing: outgoing, bytes: bytes)
        }
        var storageID: String { id.uuidString.lowercased() + "-" + (outgoing ? "out" : "in") + "-" + digest }
    }

    enum Issue: Error { case storage, unavailable, obsolete }
    private static let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete]

    static func directory(_ kind: String, temporary: Bool = false) throws -> URL {
        let manager = FileManager.default
        let base = temporary ? manager.temporaryDirectory :
            try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var root = base.appendingPathComponent(kind, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: attributes)
        if !temporary {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
        }
        return root
    }
    private func folder() throws -> URL {
        let url = try Self.directory("XMEPrivate-v1").appendingPathComponent(token, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: Self.attributes)
        return url
    }
    func load() throws -> State? {
        let location = try folder().appendingPathComponent("pair.json")
        guard FileManager.default.fileExists(atPath: location.path) else { return nil }
        let bytes = try Data(contentsOf: location)
        guard bytes.count <= 4096 else { throw Issue.storage }
        let value = try JSONDecoder().decode(State.self, from: bytes)
        guard value.local.account == account, value.local.peer == peer else { throw Issue.obsolete }
        return value
    }
    func save(_ state: State) throws {
        guard state.local.account == account, state.local.peer == peer else { throw Issue.obsolete }
        try PrivateMessageCodec.encode(state).write(to: folder().appendingPathComponent("pair.json"),
            options: [.atomic, .completeFileProtection])
    }

    private var keySelector: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "XME.private.v1",
         kSecAttrAccount as String: token, kSecAttrSynchronizable as String: false]
    }
    static func authenticate() async throws -> LAContext {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error),
              context.biometryType == .faceID, SecureEnclave.isAvailable else { throw Issue.unavailable }
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: AppLanguage.text("解锁此联系人的私密会话"))
            else { throw Issue.unavailable }
            try Task.checkCancellation()
            return context
        } catch {
            context.invalidate()
            throw error
        }
    }
    func key(_ context: LAContext) throws -> SecureEnclave.P256.KeyAgreement.PrivateKey {
        guard destroyCutoff == nil else { throw Issue.obsolete }
        var query = keySelector
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data
        else { throw Issue.unavailable }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: data, authenticationContext: context)
        guard try load()?.local.publicKey == key.publicKey.compressedRepresentation else { throw Issue.obsolete }
        return key
    }
    func create(_ context: LAContext) throws -> (State, SecureEnclave.P256.KeyAgreement.PrivateKey) {
        guard destroyCutoff == nil, try load() == nil,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                    [.privateKeyUsage, .biometryCurrentSet], nil),
              let wrapper = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                    .biometryCurrentSet, nil) else { throw Issue.unavailable }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access, authenticationContext: context)
        var entry = keySelector
        entry[kSecAttrAccessControl as String] = wrapper
        entry[kSecUseAuthenticationContext as String] = context
        entry[kSecValueData as String] = key.dataRepresentation
        let status = SecItemAdd(entry as CFDictionary, nil)
        guard status == errSecSuccess else { throw Issue.unavailable }
        let state = State(local: .init(version: 1, account: account, peer: peer,
                                      publicKey: key.publicKey.compressedRepresentation))
        do { try save(state) }
        catch { SecItemDelete(keySelector as CFDictionary); throw error }
        return (state, key)
    }
    func reset(authenticatedBy context: LAContext? = nil) throws {
        var query = keySelector
        if let context { query[kSecUseAuthenticationContext as String] = context }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Issue.unavailable }
        let location = try folder().appendingPathComponent("pair.json")
        if FileManager.default.fileExists(atPath: location.path) { try FileManager.default.removeItem(at: location) }
    }

    private func messages() throws -> URL {
        let dir = try folder().appendingPathComponent("messages", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: Self.attributes)
        return dir
    }

    /// Structurally inspect ciphertext while locked. Authentication and decoding
    /// are exclusively performed by the unlocked view. Different digests cannot overwrite one another.
    @discardableResult func retain(_ ciphertext: Data, id: UUID, outgoing: Bool, date: Date) throws -> Record {
        guard destroyCutoff == nil, !deleted(id), let pair = try load()?.pair,
              try PrivateMessageCodec.inspect(ciphertext, id: id) == pair.digest else { throw Issue.obsolete }
        let hash = SHA256.hash(data: ciphertext).map { String(format: "%02x", $0) }.joined()
        let entry = Record(id: id, date: date, outgoing: outgoing, digest: hash, bytes: ciphertext.count, pairDigest: pair.digest)
        let dir = try messages(), destination = dir.appendingPathComponent(entry.storageID, isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { return entry }
        let staging = dir.appendingPathComponent(".pending-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: Self.attributes)
        defer { try? fm.removeItem(at: staging) }
        try ciphertext.write(to: staging.appendingPathComponent("body"), options: [.atomic, .completeFileProtection])
        try PrivateMessageCodec.encode(entry).write(to: staging.appendingPathComponent("entry"),
            options: [.atomic, .completeFileProtection])
        guard destroyCutoff == nil, !deleted(id), try load()?.pair?.digest == pair.digest else { throw Issue.obsolete }
        do { try fm.moveItem(at: staging, to: destination) }
        catch { if !fm.fileExists(atPath: destination.path) { throw error } }
        return entry
    }
    func records() throws -> [Record] {
        let directory = try messages()
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]).compactMap { path in
            guard let data = try? Data(contentsOf: path.appendingPathComponent("entry")), data.count <= 1024,
                  let item = try? JSONDecoder().decode(Record.self, from: data),
                  path.lastPathComponent == item.storageID else { return nil }
            return item
        }.sorted { $0.date > $1.date }
    }
    func bytes(_ record: Record) throws -> Data {
        let path = try messages().appendingPathComponent(record.storageID).appendingPathComponent("body")
        guard let size = try path.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...PrivateMessageCodec.maxEnvelope).contains(size) else { throw Issue.storage }
        return try Data(contentsOf: path)
    }
    /// Call only after HPKE and every payload chunk are authenticated.
    /// The digest survives lock/relaunch; showing the same record again is not a new delivery.
    func acceptOpened(_ record: Record) throws {
        guard !deleted(record.id) else { throw Issue.obsolete }
        let path = try folder().appendingPathComponent("opened-" + record.id.uuidString)
        if FileManager.default.fileExists(atPath: path.path) {
            guard try Data(contentsOf: path) == Data(record.digest.utf8) else { throw Issue.obsolete }
        } else {
            try Data(record.digest.utf8).write(to: path, options: [.atomic, .completeFileProtection])
        }
    }

    func delete(_ record: Record) throws {
        // Keep only a UUID tombstone so a later sync cannot repopulate a removed copy.
        let marker = try deletedMarker(record.id)
        try Data().write(to: marker, options: [.atomic, .completeFileProtection])
        for item in try records() where item.id == record.id {
            try FileManager.default.removeItem(at: try messages().appendingPathComponent(item.storageID))
        }
    }
    private func deletedMarker(_ id: UUID) throws -> URL {
        try folder().appendingPathComponent("deleted-" + id.uuidString)
    }
    func deleted(_ id: UUID) -> Bool {
        guard let marker = try? deletedMarker(id) else { return true }
        return FileManager.default.fileExists(atPath: marker.path)
    }

    static func clearTemporary() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("XMEPrivatePlayback-v1")
        try? FileManager.default.removeItem(at: path)
    }
}
