import ChatCore
import WeChatTransport
import CoreGraphics
import Foundation
import Network
#if os(iOS)
import AVFoundation
import AVKit
import ImageIO
import UIKit
import UserNotifications
#endif

struct GroupActionError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum ContactCardSendIssue: Error { case rejected, unconfirmed }

extension NativeWorkspace {
    #if os(iOS)
    func avatarRequest(peer: String, room: String?, store: DemoStore) -> ContactAvatarRequest? {
        let epoch = avatarEpoch
        guard avatarConfigured, !cleaningLocalStorage, phase == .connected, inbox === store, appInForeground, canAccessPairingData,
              receptionGeneration != 0, !peer.isEmpty, peer.utf8.count <= 128,
              peer.caseInsensitiveCompare(account) != .orderedSame, !store.isContactRemoved(peer),
              store.contactRemovalAttempt(for: peer) == nil else { return nil }
        let family = ConversationCategory.peerFamily(peer)
        guard family == 3 || family == 4 || (room == nil && family == 2 && peer.hasSuffix("@chatroom")) else { return nil }
        if let room {
            guard room.hasSuffix("@chatroom"), store.knownGroupChat(room) != nil,
                  let roster = store.roster(for: room), roster.complete,
                  roster.members.contains(where: { $0.id == account }),
                  roster.members.contains(where: { $0.id == peer }) else { return nil }
        } else {
            guard store.canMessageIdentity(peer) else { return nil }
        }
        return .init(key: .init(peer: peer, room: room), epoch: epoch)
    }

    nonisolated private static func decodePreparedAvatar(_ pixels: Data) -> (image: UIImage, cost: Int)? {
        guard let image = UIImage(data: pixels), let bitmap = image.cgImage,
              let cost = ContactAvatarMemoryPolicy.cost(
                width: bitmap.width, height: bitmap.height, bytesPerRow: bitmap.bytesPerRow
              ) else { return nil }
        let prepared = image.preparingForDisplay() ?? image
        return (prepared, cost)
    }

    private func decodeAvatar(_ pixels: Data) -> (image: UIImage, cost: Int)? {
        guard let image = UIImage(data: pixels), let bitmap = image.cgImage,
              let cost = ContactAvatarMemoryPolicy.cost(
                width: bitmap.width, height: bitmap.height, bytesPerRow: bitmap.bytesPerRow
              ) else { return nil }
        return (image, cost)
    }

    func cachedAvatarInMemory(peer: String, room: String?, store: DemoStore) -> UIImage? {
        guard !cleaningLocalStorage, !account.isEmpty,
              (inbox === store || messageInboxForDisplay === store),
              !peer.isEmpty, peer.utf8.count <= 128,
              peer.caseInsensitiveCompare(account) != .orderedSame else { return nil }
        return avatarCache.get(ContactAvatarKey(peer: peer, room: room), at: .now)?.value
    }

    func loadDiskCachedAvatar(peer: String, room: String?, store: DemoStore) async -> UIImage? {
        guard !cleaningLocalStorage, !account.isEmpty,
              (inbox === store || messageInboxForDisplay === store),
              !peer.isEmpty, peer.utf8.count <= 128,
              peer.caseInsensitiveCompare(account) != .orderedSame else { return nil }
        let key = ContactAvatarKey(peer: peer, room: room)
        if let hit = avatarCache.get(key, at: .now)?.value { return hit }
        guard let diskCache = avatarDiskCache else { return nil }
        let loaded = await Task.detached(priority: .utility) { () -> (image: UIImage, cost: Int, refreshAfter: TimeInterval)? in
            guard let stored = diskCache.read(key),
                  let decoded = Self.decodePreparedAvatar(stored.pixels) else { return nil }
            diskCache.recordUse(key)
            return (decoded.image, decoded.cost, stored.refreshAfter)
        }.value
        guard let loaded else { return nil }
        avatarCache.put(loaded.image, for: key, at: .now, lifetime: .seconds(max(60, loaded.refreshAfter)), cost: loaded.cost)
        return loaded.image
    }

    func cachedAvatarForDisplay(peer: String, room: String?, store: DemoStore) -> UIImage? {
        guard !cleaningLocalStorage, !account.isEmpty,
              (inbox === store || messageInboxForDisplay === store),
              !peer.isEmpty, peer.utf8.count <= 128,
              peer.caseInsensitiveCompare(account) != .orderedSame else { return nil }
        let key = ContactAvatarKey(peer: peer, room: room)
        if let hit = avatarCache.get(key, at: .now) { return hit.value }
        guard let stored = avatarDiskCache?.read(key), let decoded = decodeAvatar(stored.pixels) else { return nil }
        avatarDiskCache?.recordUse(key)
        avatarCache.put(decoded.image, for: key, at: .now, lifetime: .seconds(max(60, stored.refreshAfter)), cost: decoded.cost)
        return decoded.image
    }

    func cachedAvatar(_ avatar: ContactAvatarRequest, store: DemoStore) -> UIImage? {
        let key = avatar.key
        guard avatarRequest(peer: key.peer, room: key.room, store: store) == avatar else { return nil }
        if let hit = avatarCache.get(key, at: .now) { return hit.value }
        guard let stored = avatarDiskCache?.read(key), let decoded = decodeAvatar(stored.pixels) else { return nil }
        avatarDiskCache?.recordUse(key)
        if stored.refreshAfter > 0 {
            avatarCache.put(decoded.image, for: key, at: .now, lifetime: .seconds(stored.refreshAfter), cost: decoded.cost)
        }
        return decoded.image
    }

    func loadAvatar(_ avatar: ContactAvatarRequest, store: DemoStore) async -> (image: UIImage?, refreshAfter: Duration) {
        let key = avatar.key
        let retry = ContactAvatarDiskCache.retryInterval
        func currentAvatar() -> Bool {
            !Task.isCancelled && avatarRequest(peer: key.peer, room: key.room, store: store) == avatar
        }
        let deadline = ContinuousClock.now + .seconds(16)
        while currentAvatar() {
            let now = ContinuousClock.now
            if let cached = avatarCache.get(key, at: now) {
                return (cached.value, max(.seconds(1), now.duration(to: cached.expires)))
            }
            if !avatarInFlight && !syncing && activeScopedSends == 0 &&
                store.directoryStatus != .loading && !updatingContactChanges &&
                !updatingDirectoryNames && !updatingConversationMetadata && voiceDisplay == nil { break }
            guard ContinuousClock.now < deadline else { return (nil, .seconds(30)) }
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard currentAvatar(), let owner = link else { return (nil, retry) }
        avatarInFlight = true
        defer { avatarInFlight = false }
        let lease = self.lease, generation = receptionGeneration
        var command: [String: Any] = ["action": "avatar_preview", "generation": generation, "peer": key.peer]
        if let room = key.room { command["room"] = room }
        let reply = try? await owner.call(command)
        guard receiving(owner, lease, generation), currentAvatar() else { return (nil, retry) }
        if let reply, !acceptsRead(reply, owner: owner, request: lease) { return (nil, retry) }
        if reply?.kind == "avatar_preview", let verified = reply?.avatar, verified.matches(key) {
            let decoded = await Task.detached(priority: .utility) {
                Self.decodePreparedAvatar(verified.pixels)
            }.value
            guard receiving(owner, lease, generation), currentAvatar(), let decoded else { return (nil, retry) }
            try? avatarDiskCache?.write(verified.pixels, for: key)
            let refresh: Duration = .seconds(key.room == nil ? ContactAvatarDiskCache.refreshInterval : 900)
            avatarCache.put(decoded.image, for: key, at: .now, lifetime: refresh, cost: decoded.cost)
            return (decoded.image, refresh)
        }
        // Keep showing a cached thumbnail during transient failures.
        let temporary = reply == nil || reply?.error == "busy" || reply?.error == "transport_unavailable"
        let delay = temporary ? ContactAvatarDiskCache.temporaryRetryInterval : retry
        let diskCache = avatarDiskCache
        let stale = await Task.detached(priority: .utility) { () -> (image: UIImage, cost: Int)? in
            guard let stored = diskCache?.read(key),
                  let decoded = Self.decodePreparedAvatar(stored.pixels) else { return nil }
            diskCache?.recordUse(key)
            return decoded
        }.value
        guard currentAvatar() else { return (nil, delay) }
        avatarCache.put(stale?.image, for: key, at: .now, lifetime: delay, cost: stale?.cost ?? 0)
        return (stale?.image, delay)
    }

    func channelsCoverRequest(_ key: MessageKey, in store: DemoStore, cachedOnly: Bool = false) -> ChannelsCoverRequest? {
        let epoch = avatarEpoch
        guard channelsCoverConfigured, !cleaningLocalStorage, phase == .connected, inbox === store, appInForeground,
              receptionGeneration != 0, let evidence = store.channelsCoverEvidence(for: key, cachedOnly: cachedOnly) else { return nil }
        return .init(key: key, epoch: epoch, evidence: evidence)
    }

    func loadChannelsCover(_ cover: ChannelsCoverRequest, store: DemoStore, permits: () -> Bool) async -> ChannelsCoverRead<UIImage> {
        let key = cover.key
        func currentCover() -> Bool {
            !Task.isCancelled && permits() && channelsCoverRequest(key, in: store) == cover
        }
        let deadline = ContinuousClock.now + .seconds(8)
        while currentCover() {
            if let cached = channelsCoverCache.get(cover, at: .now)?.value { return cached }
            guard channelsCoverBudget > 0 else { return .unavailable }
            if !avatarInFlight, !syncing, activeScopedSends == 0, !updatingContactChanges,
               !updatingDirectoryNames, !updatingConversationMetadata, automaticMediaTask == nil,
               voiceDisplay == nil, incomingCallNotice == nil, incomingConference == nil { break }
            guard ContinuousClock.now < deadline else { return .retry(.now + ChannelsCoverRetryPolicy.delay) }
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard currentCover(), let owner = link else { return .unavailable }
        avatarInFlight = true
        channelsCoverBudget -= 1
        defer { avatarInFlight = false }
        let lease = self.lease, generation = receptionGeneration
        let reply = try? await owner.call([
            "action": "channels_cover", "generation": generation, "media": pictureLookup(key, packet: cover.evidence)
        ])
        guard receiving(owner, lease, generation), currentCover() else { return .unavailable }
        if let reply, !acceptsRead(reply, owner: owner, request: lease) { return .unavailable }
        let now = ContinuousClock.now
        let outcome: ChannelsCoverRead<UIImage>
        let lifetime: Duration
        if reply?.kind == "channels_cover", let received = reply?.channelsCover, received.matches(key),
           let decoded = UIImage(data: received.pixels), decoded.size.width > 0, decoded.size.height > 0,
           decoded.size.width <= 512, decoded.size.height <= 512 {
            outcome = .ready(decoded)
            lifetime = .seconds(900)
        } else if ChannelsCoverRetryPolicy.isTemporary(error: reply?.error, missingReply: reply == nil) {
            outcome = .retry(now + ChannelsCoverRetryPolicy.delay)
            lifetime = ChannelsCoverRetryPolicy.delay
        } else {
            outcome = .unavailable
            lifetime = .seconds(90)
        }
        channelsCoverCache.put(outcome, for: cover, at: now, lifetime: lifetime)
        return outcome
    }
    #endif
    private func friendRequestJournal() throws -> FriendRequestJournal {
        if let friendJournal { return friendJournal }
        let path = try DiskInbox.appSupport(for: account).url.deletingPathExtension()
            .appendingPathExtension("friend-requests.json")
        let journal = try FriendRequestJournal(account: account, disk: DiskInbox(url: path),
                                               database: SQLiteInbox.appSupport(for: account))
        friendJournal = journal
        return journal
    }

    func friendRequestHistory() throws -> [FriendRequestJournal.Record] {
        guard phase == .connected else { throw FriendIssue.unavailable }
        return try friendRequestJournal().records
    }

    func forgetFriendDiscovery() {
        friendDiscovery = nil
        friendDiscoveryEpoch = UUID()
    }

    func discoverFriend(_ wxID: String) async throws -> FriendDiscovery {
        try await discoverFriend(wxID, permitted: { true })
    }

    func discoverFriend(_ wxID: String, permitted: () -> Bool) async throws -> FriendDiscovery {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !syncing, !discoveringFriend, !submittingFriend, !workingContactEdit,
              FriendDiscovery.validQuery(wxID), permitted()
        else { throw FriendIssue.unavailable }
        forgetFriendDiscovery()
        let generation = friendDiscoveryEpoch
        let request = lease
        let start = ContinuousClock.now
        discoveringFriend = true
        activeScopedSends += 1
        defer { discoveringFriend = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action":"discover_friend", "query":wxID])
        guard acceptsRead(reply, owner: owner, request: request), generation == friendDiscoveryEpoch, permitted()
        else { throw FriendIssue.unavailable }
        if reply.error == "rejected" { throw FriendIssue.noUsableMatch }
        guard reply.kind == "discovery", let result = reply.discovery, result.query == wxID, result.isValid
        else { throw FriendIssue.unavailable }
        if result.reference != nil {
            friendDiscovery = (result, start.advanced(by: .seconds(Int64(result.validForSeconds))))
        }
        return result
    }

    func prepareCardFriend(peer: String, messageID: String, packet: Data) async throws -> FriendDiscovery {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0, !discoveringFriend, !submittingFriend else {
            throw FriendIssue.unavailable
        }
        forgetFriendDiscovery()
        let generation = friendDiscoveryEpoch
        let request = lease
        let start = ContinuousClock.now
        discoveringFriend = true
        activeScopedSends += 1
        defer { discoveringFriend = false; activeScopedSends -= 1 }
        let reply = try await owner.call([
            "action": "prepare_card_friend",
            "generation": receptionGeneration,
            "peer": peer,
            "message_id": messageID,
            "packet": packet.base64EncodedString(),
        ])
        guard acceptsRead(reply, owner: owner, request: request), generation == friendDiscoveryEpoch else {
            throw FriendIssue.unavailable
        }
        if reply.error == "rejected" { throw FriendIssue.noUsableMatch }
        guard reply.kind == "discovery", let result = reply.discovery, result.isValid else {
            throw FriendIssue.unavailable
        }
        if result.reference != nil {
            friendDiscovery = (result, start.advanced(by: .seconds(Int64(result.validForSeconds))))
        }
        return result
    }

    func sendContactCard(to recipient: String, contactUsername: String, store: DemoStore, lease request: UUID) async throws -> String {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              connectedInboxLease(store: store) == request, store.canMessageIdentity(recipient),
              store.permitsContactCard(contactUsername), let owner = link, receptionGeneration != 0 else {
            throw NativeIssue.unavailable
        }
        let generation = receptionGeneration
        let operation = UUID().uuidString.lowercased()
        let clientID = TextDelivery.protocolID(for: operation)
        let createdAt = UInt32(max(1, Int(Date().timeIntervalSince1970)))
        var payload: [String: Any] = [
            "action": "send_contact_card",
            "generation": generation,
            "recipient": recipient,
            "contact_username": contactUsername == account ? "self" : contactUsername,
            "client_id": clientID,
            "created_at": createdAt,
        ]
        // A card may disclose the contact's nickname, never our private remark or alias.
        let target = contactUsername == "self" ? account : contactUsername
        if let inbox, inbox.snapshot.account == account, !inbox.isContactRemoved(target) {
            let row = inbox.snapshot.directory?.contacts[target]
            let stored = row?.id == target ? row?.nickname : nil
            if let nick = (stored ?? (target == account ? ownNickname : nil))?.trimmingCharacters(in: .whitespacesAndNewlines),
               DirectoryCache.validLabel(nick) {
                payload["nickname_hint"] = ["account": account, "username": target, "nickname": nick]
            }
        }
        let reply = try await owner.call(payload)
        guard acceptsRead(reply, owner: owner, request: request), receiving(owner, request, generation),
              connectedInboxLease(store: store) == request else {
            throw NativeIssue.unavailable
        }
        if reply.kind == "contact_card_rejected" { throw ContactCardSendIssue.rejected }
        guard reply.kind == "contact_card_sent", reply.accepted == true,
              let id = reply.serverID, let value = UInt64(id), value > 0, String(value) == id
        else { throw ContactCardSendIssue.unconfirmed }
        await refresh()
        guard acceptsRead(reply, owner: owner, request: request), receiving(owner, request, generation),
              connectedInboxLease(store: store) == request else {
            throw ContactCardSendIssue.unconfirmed
        }
        return id
    }

    func submitFriend(_ selected: FriendDiscovery, greeting: String, privacy: FriendPrivacy) async -> FriendRequestOutcome {
        await submitFriend(selected, greeting: greeting, privacy: privacy, reviewed: nil, permitted: { true })
    }

    func submitFriend(_ selected: FriendDiscovery, greeting: String, privacy: FriendPrivacy,
                      reviewed: ReviewedFriendSend?, permitted: () -> Bool) async -> FriendRequestOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link, !syncing, !discoveringFriend, !submittingFriend, !workingContactEdit,
              selected.isValid, let ref = selected.reference, let proof = friendDiscovery,
              proof.match == selected, ContinuousClock.now < proof.until,
              FriendDiscovery.validGreeting(greeting), permitted(),
              let journal = try? friendRequestJournal()
        else { return .notSubmitted }
        if let reviewed {
            guard ReviewedFriendSend(operation: reviewed.operation, peer: selected.peer, greeting: greeting) == reviewed
            else { return .notSubmitted }
            if let receipt = journal.reviewedRecord(operation: reviewed.operation) {
                guard receipt.peer == selected.peer, receipt.reviewFingerprint == reviewed.fingerprint else { return .notSubmitted }
                return receipt.outcome == .submitting ? .needsReview : receipt.outcome
            }
        }
        guard let record = try? journal.begin(peer: selected.peer, reviewed: reviewed) else { return .notSubmitted }
        let request = lease
        forgetFriendDiscovery()
        submittingFriend = true
        activeScopedSends += 1
        defer { submittingFriend = false; activeScopedSends -= 1 }
        var intent: [String: Any] = [
            "operation":record.operation, "account":account, "peer":selected.peer,
            "reference":ref, "greeting":greeting
        ]
        if let fields = privacy.wire { intent["privacy"] = fields }
        let outcome: FriendRequestOutcome
        do {
            let reply = try await owner.call(["action":"send_friend_request", "intent":intent])
            switch reply.kind {
            case "friend_request_accepted": outcome = .accepted
            case "rejected": outcome = .rejected
            case "not_submitted": outcome = .notSubmitted
            default: outcome = .needsReview
            }
            if current(owner, request), reply.error == "approval_required" {
                retire(as: .failed(issue(reply.error)))
            }
        } catch { outcome = .needsReview }
        do { try journal.finish(record, outcome: outcome); return outcome }
        catch { return .needsReview }
    }

    func submitFriendAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent,
                                privacy: FriendPrivacy) async -> FriendRequestOutcome {
        await submitFriendAcceptance(record, request: request, privacy: privacy, permitted: { true })
    }

    #if os(iOS)
    #endif

    private func submitFriendAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent,
                                        privacy: FriendPrivacy, permitted: () -> Bool) async -> FriendRequestOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !syncing, !discoveringFriend, !submittingFriend, !workingContactEdit, let packet = request.protectedPacket,
              inbox?.ownsPendingAcceptance(record, request: request) == true,
              permitted() else { return .notSubmitted }
        let leaseToken = lease
        submittingFriend = true
        activeScopedSends += 1
        defer { submittingFriend = false; activeScopedSends -= 1 }
        var contact: [String: Any] = [
            "account":account, "operation":record.operation, "peer":record.peer,
            "server_id":record.serverID, "packet":packet.base64EncodedString()
        ]
        if let fields = privacy.wire { contact["privacy"] = fields }
        do {
            let reply = try await owner.call(["action":"accept_incoming_friend", "intent":contact])
            if current(owner, leaseToken), reply.error == "approval_required" {
                retire(as: .failed(issue(reply.error)))
            }
            switch reply.kind {
            case "friend_request_accepted": return .accepted
            case "not_submitted": return .notSubmitted
            case "rejected": return .rejected
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func refreshDirectory() async {
        guard let owner = link, let inbox, inbox.directoryStatus != .loading else { return }
        let request = lease, generation = receptionGeneration
        guard generation != 0, receiving(owner, request, generation) else { return }
        await syncDirectory(owner, inbox: inbox, request: request, generation: generation, pageLimit: 4)
        await syncOpenIMContacts(force: true)
        let labelsOk = await refreshContactLabels()
        if (labelsOk || !inbox.contactLabels().isEmpty), !inbox.pendingContactLabelPeers().isEmpty {
            await refreshMissingContactLabels(in: inbox)
        }
        // A stale inventory page alone cannot restore a removed relationship.
        // Resolve a few returning IDs with authenticated full contact reads.
        guard current(owner, request), self.inbox === inbox, !Task.isCancelled,
              inbox.directoryStatus == .updated || inbox.directoryStatus == .partial else { return }
        for peer in inbox.contactsReappearingInDirectory().prefix(4) {
            guard receiving(owner, request, generation), !workingContactEdit else { return }
            _ = try? await loadContactRemoval(peer)
        }
    }

    @discardableResult
    func refreshContactLabels() async -> Bool {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              receptionGeneration != 0 else { return false }
        let request = lease, generation = receptionGeneration
        guard receiving(owner, request, generation),
              let reply = try? await owner.call(["action": "contact_labels", "generation": generation]),
              receiving(owner, request, generation), self.inbox === inbox,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "contact_labels", let labels = reply.labels else { return false }
        return inbox.saveContactLabels(labels)
    }

    func refreshMissingContactLabels(in store: DemoStore) async {
        guard !Task.isCancelled, phase == .connected, appInForeground, inbox === store,
              let owner = link, receptionGeneration != 0 else { return }
        let request = lease, generation = receptionGeneration
        var attempted: Set<String> = []
        while !Task.isCancelled, receiving(owner, request, generation), appInForeground, inbox === store {
            let missing = store.pendingContactLabelPeers(excluding: attempted)
            guard !missing.isEmpty else { return }
            var index = 0
            while index < missing.count {
                guard receiving(owner, request, generation), appInForeground, inbox === store,
                      !Task.isCancelled else { return }
                let end = min(index + 2, missing.count)
                let batch = Array(missing[index..<end])
                index = end
                var returnedIDs: Set<String> = []
                if let reply = try? await owner.call(["action": "directory_names", "generation": generation, "peers": batch]),
                   receiving(owner, request, generation), self.inbox === store,
                   acceptsRead(reply, owner: owner, request: request),
                   reply.kind == "directory_names", let rows = reply.directoryNames {
                    store.rememberContactLabels(rows, requested: batch)
                    returnedIDs = Set(rows.map(\.id))
                }
                let unreturned = batch.filter { !returnedIDs.contains($0) }
                if !unreturned.isEmpty && batch.count > 1 {
                    for peer in unreturned {
                        guard receiving(owner, request, generation), appInForeground, inbox === store,
                              !Task.isCancelled else { return }
                        if let reply = try? await owner.call(["action": "directory_names", "generation": generation, "peers": [peer]]),
                           receiving(owner, request, generation), self.inbox === store,
                           acceptsRead(reply, owner: owner, request: request),
                           reply.kind == "directory_names", let rows = reply.directoryNames {
                            store.rememberContactLabels(rows, requested: [peer])
                            returnedIDs.formUnion(rows.map(\.id))
                        }
                    }
                }
                for peer in batch where !returnedIDs.contains(peer) {
                    attempted.insert(peer)
                }
            }
        }
    }

    func syncDirectory(_ owner: NativeLink, inbox: DemoStore, request: UUID, generation: UInt64, pageLimit: Int) async {
        func allowed() -> Bool { receiving(owner, request, generation) && self.inbox === inbox }
        guard allowed(), inbox.directoryStatus != .loading else { return }
        await inbox.refreshDirectory(pageLimit: pageLimit, authorized: allowed) { cursor in
            guard allowed() else { throw NativeIssue.unavailable }
            let reply = try await owner.call(["action": "directory", "generation": generation,
                                               "contacts": cursor.contacts, "rooms": cursor.rooms])
            guard allowed(), self.acceptsRead(reply, owner: owner, request: request),
                  reply.kind == "directory", let directory = reply.directory else { throw NativeIssue.invalidReply }
            return directory
        }
        guard allowed() else { return }
        directoryInventory.completed(inbox.directoryStatus, at: .now)
        if inbox.directoryStatus == .updated || (pageLimit > 1 && inbox.directoryStatus == .partial) {
            directoryNameRound = UUID()
        }
        await syncOpenIMContacts(force: true)
    }

    func syncOpenIMContacts(force: Bool = false) async {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              receptionGeneration != 0 else { return }
        if updatingOpenIMContacts { return }
        let request = lease, generation = receptionGeneration
        if !force && openIMContactsSyncedLease == request { return }
        openIMContactsSyncedLease = request
        updatingOpenIMContacts = true
        openIMSyncError = nil
        defer { updatingOpenIMContacts = false }
        guard receiving(owner, request, generation) else {
            if openIMContactsSyncedLease == request { openIMContactsSyncedLease = nil }
            return
        }
        do {
            let reply = try await owner.call([
                "action": "sync_openim_contacts",
                "generation": generation,
                "message_cursor": inbox.snapshot.cursor
            ])
            guard receiving(owner, request, generation), self.inbox === inbox else { return }
            guard acceptsRead(reply, owner: owner, request: request), reply.kind == "openim_contacts" else {
                if openIMContactsSyncedLease == request { openIMContactsSyncedLease = nil }
                openIMSyncError = reply.error ?? AppLanguage.text("企业微信同步返回异常")
                return
            }
            let rows = reply.directoryNames ?? []
            _ = inbox.rememberOpenIMContacts(rows)
            openIMSyncError = nil
            if !force && rows.isEmpty && openIMContactsSyncedLease == request {
                openIMContactsSyncedLease = nil
            }
        } catch {
            if openIMContactsSyncedLease == request { openIMContactsSyncedLease = nil }
            openIMSyncError = error.localizedDescription
        }
    }

    func forgetRemarkSelection() {
        remarkSnapshot = nil
        remarkEpoch = UUID()
    }

    func loadContactRemark(_ peer: String, permitted: () -> Bool = { true }) async throws -> ContactRemarkSnapshot {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              ContactRemarkSnapshot.validPeer(peer), peer != account, inbox.isKnownIdentity(peer),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetRemarkSelection()
        let generation = remarkEpoch
        let scope = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action":"open_remark", "peer":peer])
        guard acceptsRead(reply, owner: owner, request: scope), generation == remarkEpoch, permitted(),
              reply.kind == "remark", let observation = reply.remark,
              observation.profile.id == peer, observation.isValid,
              inbox.observeContactRemark(observation, requested: peer)
        else { throw NativeIssue.unavailable }
        remarkSnapshot = observation
        return observation
    }

    func submitContactRemark(_ claim: ContactRemarkAttempt) async -> ContactRemarkResult {
        await submitContactRemark(claim, permitted: { true })
    }

    private func submitContactRemark(_ claim: ContactRemarkAttempt, permitted: () -> Bool) async -> ContactRemarkResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              remarkSnapshot?.profile.id == claim.peer, remarkSnapshot?.version == claim.expectedVersion,
              inbox?.ownsPendingRemark(claim) == true, permitted() else { return .init(.notSubmitted) }
        let request = lease
        let generation = remarkEpoch
        remarkSnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"submit_remark", "intent":[
                "account":account, "peer":claim.peer, "operation":claim.operation,
                "expected_version":claim.expectedVersion, "desired":claim.desired
            ]])
            guard reply.kind == "remark_outcome", let result = reply.remarkOutcome
            else { return .init(.needsReview) }
            let checked = result.checked(for: claim)
            if current(owner, request), result.approvalRequired {
                endRejectedConnection("approval_required")
            } else if current(owner, request), generation == remarkEpoch,
                      checked.status == .stale || checked.status == .confirmed {
                remarkSnapshot = checked.observed
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func forgetPrivacySelection() {
        privacySnapshot = nil
        privacyEpoch = UUID()
    }

    func loadContactPrivacy(_ peer: String, permitted: () -> Bool = { true }) async throws -> ContactPrivacySnapshot {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              ContactRemarkSnapshot.validPeer(peer), peer != account, inbox.isKnownIdentity(peer),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetPrivacySelection()
        let generation = privacyEpoch
        let scope = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action":"open_contact_privacy", "peer":peer])
        guard acceptsRead(reply, owner: owner, request: scope), generation == privacyEpoch, permitted(),
              reply.kind == "contactPrivacy", let observation = reply.contactPrivacy,
              observation.peer == peer, observation.isValid,
              inbox.observeContactPrivacy(observation, requested: peer) else { throw NativeIssue.unavailable }
        privacySnapshot = observation
        return observation
    }

    func submitContactPrivacy(_ claim: ContactPrivacyAttempt) async -> ContactPrivacyResult {
        await submitContactPrivacy(claim, permitted: { true })
    }

    private func submitContactPrivacy(_ claim: ContactPrivacyAttempt, permitted: () -> Bool) async -> ContactPrivacyResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              privacySnapshot?.peer == claim.peer, privacySnapshot?.version == claim.expectedVersion,
              inbox?.ownsPendingPrivacy(claim) == true, permitted() else { return .init(.notSubmitted) }
        let request = lease
        let generation = privacyEpoch
        privacySnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"submit_contact_privacy", "intent":[
                "account":account, "peer":claim.peer, "operation":claim.operation,
                "expected_version":claim.expectedVersion, "desired":claim.desired.selectionWire
            ]])
            guard reply.kind == "privacy_outcome", let result = reply.privacyOutcome else { return .init(.needsReview) }
            let checked = result.checked(for: claim)
            if current(owner, request), result.approvalRequired {
                endRejectedConnection("approval_required")
            } else if current(owner, request), generation == privacyEpoch,
                      checked.status == .stale || checked.status == .confirmed || checked.status == .partial {
                privacySnapshot = checked.observed
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func forgetRemovalSelection() {
        removalSnapshot = nil
        removalEpoch = UUID()
    }

    func loadContactRemoval(_ peer: String) async throws -> ContactRemovalSnapshot {
        try await loadContactRemoval(peer, permitted: { true })
    }

    func loadContactRemoval(_ peer: String, permitted: () -> Bool) async throws -> ContactRemovalSnapshot {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              ContactRemarkSnapshot.validPeer(peer), peer != account, inbox.isKnownIdentity(peer),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetRemovalSelection()
        let generation = removalEpoch
        let scope = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action":"open_contact_removal", "peer":peer])
        guard acceptsRead(reply, owner: owner, request: scope), generation == removalEpoch, permitted(),
              reply.kind == "contactRemoval", let observation = reply.contactRemoval,
              observation.peer == peer, observation.isValid,
              inbox.observeContactRemoval(observation, requested: peer) else { throw NativeIssue.unavailable }
        removalSnapshot = observation
        return observation
    }

    func submitContactRemoval(_ attempt: ContactRemovalAttempt) async -> ContactRemovalResult {
        await submitContactRemoval(attempt, permitted: { true })
    }

    func submitContactRemoval(_ attempt: ContactRemovalAttempt, permitted: () -> Bool) async -> ContactRemovalResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              removalSnapshot?.peer == attempt.peer, removalSnapshot?.version == attempt.expectedVersion,
              removalSnapshot?.member == true, inbox?.ownsPendingRemoval(attempt) == true, permitted()
        else { return .init(.notSubmitted) }
        let request = lease
        let generation = removalEpoch
        removalSnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"submit_contact_removal", "intent":[
                "account":account, "peer":attempt.peer, "operation":attempt.operation,
                "expected_version":attempt.expectedVersion
            ]])
            guard reply.kind == "removal_outcome", let result = reply.removalOutcome
            else { return .init(.needsReview) }
            let checked = result.checked(for: attempt)
            if current(owner, request), result.approvalRequired {
                endRejectedConnection("approval_required")
            } else if current(owner, request), generation == removalEpoch, checked.status == .stale {
                removalSnapshot = checked.observed
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func submitGroupCreation(_ attempt: GroupCreationAttempt) async -> GroupCreationResult {
        await submitGroupCreation(attempt, permitted: { true })
    }

    private func submitGroupCreation(_ attempt: GroupCreationAttempt, permitted: () -> Bool) async -> GroupCreationResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              let inbox, inbox.ownsPendingGroupCreation(attempt),
              attempt.draft.members.allSatisfy(inbox.isSavedGroupCandidate), permitted()
        else { return .init(.notSubmitted, operation: attempt.operation) }
        let request = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        var intent: [String: Any] = ["account":account, "operation":attempt.operation, "members":attempt.draft.members]
        if let name = attempt.draft.name { intent["name"] = name }
        do {
            let reply = try await owner.call(["action":"create_chatroom", "intent":intent])
            guard reply.kind == "group_creation", let result = reply.groupCreation
            else { return .init(.needsReview) }
            let checked = result.checked(for: attempt)
            if current(owner, request), checked.approvalRequired {
                endRejectedConnection("approval_required")
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func forgetGroupManagementSelection() {
        groupManagementSnapshot = nil
        groupManagementEpoch = UUID()
    }

    func loadGroupManagement(_ room: String, permitted: () -> Bool = { true }) async throws -> GroupManagementSnapshot? {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              GroupCreationDraft.validRoom(room), inbox.isKnownIdentity(room),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetGroupManagementSelection()
        let generation = groupManagementEpoch
        let request = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let checkingDeparture = inbox.isGroupDeparturePending(room) || inbox.isGroupDeparted(room)
        let reply = try await owner.call(["action": "open_group_management", "room": room,
                                          "check_departure": checkingDeparture])
        guard acceptsRead(reply, owner: owner, request: request), generation == groupManagementEpoch, permitted(),
              reply.kind == "groupManagement", let read = reply.groupManagement
        else { throw NativeIssue.unavailable }
        if let departed = read.departedRoom {
            guard checkingDeparture, departed == room, read.snapshot == nil,
                  inbox.rememberGroupDeparture(requested: room) else { throw NativeIssue.unavailable }
            return nil
        }
        guard let observed = read.snapshot, inbox.rememberGroupManagement(observed, requested: room) else {
            throw NativeIssue.unavailable
        }
        groupManagementSnapshot = observed
        return observed
    }

    func submitGroupEdit(_ attempt: GroupEditAttempt) async -> GroupEditResult {
        await submitGroupEdit(attempt, permitted: { true })
    }

    private func submitGroupEdit(_ attempt: GroupEditAttempt, permitted: () -> Bool) async -> GroupEditResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              (attempt.change.kind != .leave || activeScopedSends == 0),
              groupManagementSnapshot?.version == attempt.expectedVersion,
              groupManagementSnapshot?.room == attempt.change.room,
              groupManagementSnapshot?.permits(attempt.change, own: account) == true,
              let inbox, inbox.ownsPendingGroupEdit(attempt),
              (attempt.change.kind != .add || attempt.change.members.allSatisfy(inbox.isSavedGroupCandidate)), permitted()
        else { return .init(.notSubmitted, operation: attempt.operation) }
        let generation = groupManagementEpoch
        let request = lease
        groupManagementSnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action": "edit_group", "intent": [
                "account": account, "operation": attempt.operation, "expected_version": attempt.expectedVersion,
                "change": attempt.change.wire
            ]])
            guard reply.kind == "group_edit", let outcome = reply.groupEdit else { return .init(.needsReview) }
            let result = outcome.checked(for: attempt, own: account)
            if current(owner, request), result.approvalRequired { endRejectedConnection("approval_required") }
            else if current(owner, request), generation == groupManagementEpoch,
                    result.status == .confirmed || result.status == .stale {
                groupManagementSnapshot = result.observed
            }
            return result
        } catch { return .init(.needsReview) }
    }

    func forgetThreadPreferenceSelection() {
        threadPreferenceSnapshot = nil
        threadPreferenceEpoch = UUID()
    }

    func loadThreadPreferences(_ id: String, permitted: () -> Bool = { true }) async throws -> ThreadPreferences {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              ThreadPreferences.validThread(id), inbox.canMessageIdentity(id),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetThreadPreferenceSelection()
        let generation = threadPreferenceEpoch
        let request = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action": "open_thread_preferences", "thread": id])
        guard acceptsRead(reply, owner: owner, request: request), generation == threadPreferenceEpoch, permitted(),
              reply.kind == "threadPreferences", let read = reply.threadPreferences,
              inbox.rememberThreadPreferences(read, requested: id) else { throw NativeIssue.unavailable }
        threadPreferenceSnapshot = read
        return read
    }

    func submitThreadPreference(_ attempt: ThreadPreferenceAttempt) async -> ThreadPreferenceResult {
        await submitThreadPreference(attempt, permitted: { true })
    }

    private func submitThreadPreference(_ attempt: ThreadPreferenceAttempt,
                                        permitted: () -> Bool) async -> ThreadPreferenceResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              let selected = threadPreferenceSnapshot, selected.version == attempt.expectedVersion,
              selected.thread == attempt.thread, selected.supports(attempt.kind),
              selected.value(attempt.kind) == !attempt.value,
              selected.unfolds(attempt.kind, to: attempt.value) == attempt.requireUnfold,
              inbox?.ownsThreadPreference(attempt) == true, permitted()
        else { return .init(.notSubmitted, operation: attempt.operation) }
        let generation = threadPreferenceEpoch
        let request = lease
        threadPreferenceSnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"edit_thread_preference", "intent":[
                "account":account, "thread":attempt.thread, "operation":attempt.operation,
                "expected_version":attempt.expectedVersion, "kind":attempt.kind.rawValue,
                "value":attempt.value, "require_unfold":attempt.requireUnfold
            ]])
            guard reply.kind == "thread_preference_outcome", let result = reply.threadPreferenceOutcome
            else { return .init(.needsReview) }
            let checked = result.checked(for: attempt, own: account)
            if current(owner, request), checked.approvalRequired { endRejectedConnection("approval_required") }
            else if current(owner, request), generation == threadPreferenceEpoch,
                    checked.status == .confirmed || checked.status == .stale {
                threadPreferenceSnapshot = checked.observed
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func submitConversationRead(_ attempt: ConversationReadAttempt) async -> ConversationReadResult {
        await submitConversationRead(attempt, permitted: { true })
    }

    private func submitConversationRead(_ attempt: ConversationReadAttempt,
                                        permitted: () -> Bool) async -> ConversationReadResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !syncing, !workingContactEdit, !submittingFriend,
              inbox?.ownsConversationRead(attempt) == true, permitted()
        else { return .init(.notSubmitted, operation: attempt.operation, boundary: attempt.boundary) }
        let request = lease
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"notify_conversation_read","intent":[
                "account":account, "confirmed_thread":attempt.boundary.thread, "operation":attempt.operation,
                "boundary":attempt.boundary.wire
            ]])
            guard reply.kind == "conversation_read", let outcome = reply.readOutcome else { return .init(.needsReview) }
            let checked = outcome.checked(for: attempt)
            if current(owner, request), checked.approvalRequired { endRejectedConnection("approval_required") }
            return checked
        } catch { return .init(.needsReview) }
    }

    func refreshConversationMetadata(_ peers: [String], for inbox: DemoStore) async -> Set<String> {
        let batches = ConversationMetadataPass.batches(peers)
        guard !batches.isEmpty, !updatingConversationMetadata, let owner = link else { return [] }
        let request = lease, generation = receptionGeneration
        func ready() -> Bool {
            guard receiving(owner, request, generation), self.inbox === inbox,
                  !syncing, activeScopedSends == 0, !workingContactEdit, !updatingContactChanges,
                  !updatingDirectoryNames, incomingCallNotice == nil, incomingConference == nil else { return false }
            #if os(iOS)
            guard voiceDisplay == nil, !avatarInFlight else { return false }
            #endif
            return true
        }
        guard ready() else { return [] }
        updatingConversationMetadata = true
        defer {
            if current(owner, request), receptionGeneration == generation { updatingConversationMetadata = false }
        }
        var attempted = Set<String>()
        for batch in batches {
            guard ready() else { break }
            let active = batch.filter { inbox.isKnownIdentity($0) && inbox.needsConversationMetadata($0) }
            if active.isEmpty { continue }
            var baseline: [String: ContactProfile] = [:]
            for peer in active { baseline[peer] = inbox.snapshot.directory?.contacts[peer] }
            guard let reply = try? await owner.call(["action":"conversation_contacts", "generation":generation, "peers":active]),
                  receiving(owner, request, generation), self.inbox === inbox,
                  acceptsRead(reply, owner: owner, request: request) else { break }
            if reply.error == "rejected" || reply.error == "invalid_page" {
                attempted.formUnion(active)
                continue
            }
            guard reply.kind == "conversation_contacts", let contacts = reply.conversationContacts else { break }
            if inbox.rememberConversationContacts(contacts, requested: Set(active), baseline: baseline) {
                attempted.formUnion(active)
            }
        }
        return attempted
    }

    func refreshContact(_ peer: String) async -> Bool {
        guard phase == .connected, peer != Chat.fileTransferID, let owner = link,
              let inbox, inbox.isKnownIdentity(peer) else { return false }
        let request = lease
        do {
            let reply = try await owner.call(["action": "contact", "peer": peer])
            guard acceptsRead(reply, owner: owner, request: request), reply.kind == "contact", let card = reply.contact else {
                return false
            }
            guard inbox.rememberContact(card, requested: peer) else { return false }
            #if os(iOS)
            avatarDiskCache?.invalidate(.init(peer: peer, room: nil))
            avatarCache.invalidate { $0.peer == peer }
            avatarEpoch = UUID()
            #endif
            return true
        } catch { return false }
    }

    func refreshGroupAnnouncement(_ room: String, owner: NativeLink, inbox: DemoStore,
                                          lease request: UUID, generation: UInt64) async {
        guard receiving(owner, request, generation), self.inbox === inbox, inbox.groupAnnouncementNeedsRefresh(room),
              inbox.canReadLocalThread(room) else { return }
        guard let reply = try? await owner.call(["action": "group_announcement", "room": room, "generation": generation]),
              receiving(owner, request, generation), self.inbox === inbox,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "group_announcement", let detail = reply.groupAnnouncement
        else { return }
        _ = inbox.rememberGroupAnnouncement(detail, requested: room)
    }

    func refreshRoster(_ room: String, foreground: UInt64? = nil) async -> Bool {
        guard phase == .connected, let owner = link, let inbox,
              room.hasSuffix("@chatroom"), inbox.isKnownIdentity(room) else { return false }
        let request = lease
        guard foreground.map({ receiving(owner, request, $0) }) ?? true else { return false }
        do {
            var input: [String: Any] = ["action": "roster", "room": room]
            if let foreground { input["generation"] = foreground }
            let reply = try await owner.call(input)
            guard !Task.isCancelled, foreground.map({ receiving(owner, request, $0) }) ?? true,
                  self.inbox === inbox, acceptsRead(reply, owner: owner, request: request),
                  reply.kind == "roster", let roster = reply.roster else {
                return false
            }
            guard inbox.rememberRoster(roster, requested: room) else { return false }
            #if os(iOS)
            avatarCache.invalidate { $0.room == room || $0.peer == room }
            avatarEpoch = UUID()
            #endif
            return true
        } catch { return false }
    }

    func loadGroupQRCode(room: String) async -> Result<GroupQRCodePayload, GroupActionError> {
        guard phase == .connected, let owner = link, let inbox,
              GroupCreationDraft.validRoom(room), inbox.isKnownIdentity(room) else {
            return .failure(.init(message: AppLanguage.text("当前未连接账号")))
        }
        let request = lease
        let generation = receptionGeneration
        guard generation != 0 else { return .failure(.init(message: AppLanguage.text("会话未就绪"))) }
        do {
            let reply = try await owner.call([
                "action": "group_qrcode",
                "generation": generation,
                "room": room,
            ])
            guard acceptsRead(reply, owner: owner, request: request),
                  reply.kind == "groupQRCode", let payload = reply.groupQRCode else {
                return .failure(.init(message: reply.error ?? AppLanguage.text("获取群二维码失败")))
            }
            return .success(payload)
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func setGroupAnnouncement(room: String, text: String) async -> Result<Void, GroupActionError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, GroupManagementSnapshot.validAnnouncement(trimmed) else {
            return .failure(.init(message: AppLanguage.text("群公告内容不能为空或包含不支持的字符")))
        }
        guard phase == .connected, let owner = link, let inbox,
              GroupCreationDraft.validRoom(room), inbox.isKnownIdentity(room) else {
            return .failure(.init(message: AppLanguage.text("当前未连接账号")))
        }
        let request = lease
        let generation = receptionGeneration
        guard generation != 0 else { return .failure(.init(message: AppLanguage.text("会话未就绪"))) }
        do {
            let reply = try await owner.call([
                "action": "set_group_announcement",
                "generation": generation,
                "room": room,
                "announcement": trimmed,
            ])
            guard current(owner, request),
                  reply.kind == "group_announcement_set", reply.accepted == true else {
                return .failure(.init(message: reply.error ?? AppLanguage.text("发布群公告失败")))
            }
            return .success(())
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func setGroupRemark(room: String, remark: String) async -> Result<Void, GroupActionError> {
        let trimmed = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .connected, let owner = link, let inbox,
              GroupCreationDraft.validRoom(room), inbox.isKnownIdentity(room) else {
            return .failure(.init(message: AppLanguage.text("当前未连接账号")))
        }
        let request = lease
        let generation = receptionGeneration
        guard generation != 0 else { return .failure(.init(message: AppLanguage.text("会话未就绪"))) }
        do {
            let reply = try await owner.call([
                "action": "set_group_remark",
                "generation": generation,
                "room": room,
                "remark": trimmed,
            ])
            guard current(owner, request),
                  reply.kind == "group_remark_set", reply.accepted == true else {
                return .failure(.init(message: reply.error ?? AppLanguage.text("修改群备注失败")))
            }
            _ = await refreshContact(room)
            return .success(())
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func setGroupSavedToContacts(room: String, saved: Bool) async -> Result<Void, GroupActionError> {
        guard phase == .connected, let owner = link, let inbox,
              GroupCreationDraft.validRoom(room), inbox.isKnownIdentity(room) else {
            return .failure(.init(message: AppLanguage.text("当前未连接账号")))
        }
        let request = lease
        let generation = receptionGeneration
        guard generation != 0 else { return .failure(.init(message: AppLanguage.text("会话未就绪"))) }
        do {
            let reply = try await owner.call([
                "action": "set_group_saved_to_contacts",
                "generation": generation,
                "room": room,
                "saved": saved,
            ])
            guard current(owner, request),
                  reply.kind == "group_saved_set", reply.accepted == true else {
                return .failure(.init(message: reply.error ?? AppLanguage.text("更新通讯录保存状态失败")))
            }
            return .success(())
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }
}

extension NativeWorkspace {
    /// Ask WeChat to authorize a web address for this account. Returns nil when the account is not
    /// connected or the request failed; the caller then loads the address without account identity.
    func resolveWeChatWebPage(url: URL, scene: WeChatWebScene, reason: UInt32 = 0, peerID: String? = nil,
                              referer: URL? = nil, cookieBase64: String? = nil) async -> WeChatWebResolution? {
        guard !Task.isCancelled, phase == .connected, appInForeground, let owner = link,
              receptionGeneration != 0 else { return nil }
        let request = lease, generation = receptionGeneration
        guard receiving(owner, request, generation) else { return nil }
        #if os(iOS)
        let platform = "ios"
        #else
        let platform = "macos"
        #endif
        var payload: [String: Any] = [
            "action": "web_a8key", "generation": generation, "url": url.absoluteString,
            "scene": scene.rawValue, "reason": reason, "platform": platform, "language": "zh_CN",
        ]
        if let peerID, !peerID.isEmpty { payload["friend_username"] = peerID }
        if let referer { payload["referer"] = referer.absoluteString }
        if let cookieBase64, !cookieBase64.isEmpty { payload["cookie_base64"] = cookieBase64 }
        guard let reply = try? await owner.call(payload), receiving(owner, request, generation),
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "web_a8key" else { return nil }
        return reply.webA8Key
    }
}
