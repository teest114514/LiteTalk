import Foundation

private final class FileTransferDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
private final class FileTransferDriver: TextSubmissionDriver, FileSubmissionDriver {
    let account: String
    let disk: FileTransferDisk
    var operations: [String] = []

    init(account: String, disk: FileTransferDisk) {
        self.account = account
        self.disk = disk
    }

    private func check(_ delivery: TextDelivery, recipient: String) {
        precondition(delivery.account == account && delivery.recipient == "filehelper" && recipient == "filehelper")
        precondition(delivery.phase == .submitting && !operations.contains(delivery.operation))
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(snapshot.messages.contains { $0.delivery == delivery })
        operations.append(delivery.operation)
    }

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        check(intent.delivery, recipient: intent.confirmedRecipient)
        return .accepted("301")
    }

    func submitFile(_ intent: FileSubmission) async -> TextSubmissionOutcome {
        check(intent.delivery, recipient: intent.confirmedRecipient)
        return .accepted("302")
    }
}

@MainActor @main
private enum FileTransferAssistantChecks {
    static func main() async throws {
        let account = "fixture_owner", peer = "filehelper"
        let disk = FileTransferDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let before = disk.bytes
        precondition(store.fileTransferConversation?.id == peer)
        precondition(store.chats.isEmpty && store.history(peer).isEmpty)
        precondition(store.canMessageIdentity(peer) && !store.canMessageIdentity("FileHelper"))
        precondition(!store.canMessageIdentity("weixin") && !store.canMessageIdentity(account))
        precondition(!GroupCreationDraft.validMember(peer, own: account))
        precondition(store.pickableConversations("文件传输 filehelper", scope: .nonGroup, excluding: []).map(\.id) == [peer])
        precondition(store.pickableConversations("filehelper", scope: .groups, excluding: []).isEmpty)
        precondition(store.inboxSearch(peer, scope: .others, messageCategories: [], messageLimit: 1).others.map(\.id) == [peer])
        precondition(store.inboxSearch(peer, scope: .contacts, messageCategories: [], messageLimit: 1).isEmpty)
        precondition(disk.bytes == before && store.snapshot.directory == nil)

        let fixture = DemoStore(source: FixturePacketSource(), disk: FileTransferDisk())
        precondition(fixture.fileTransferConversation == nil && !fixture.canMessageIdentity(peer))
        precondition(DemoStore(liveAccount: peer, disk: FileTransferDisk()).fileTransferConversation == nil)

        let ok = FileTransferDriver(account: account, disk: disk)
        let foreign = FileTransferDriver(account: "fixture_other", disk: disk)
        let key = store.enqueueText("synthetic note", to: peer)!
        let file = try OutgoingFile(name: "fixture.txt", bytes: Data("synthetic attachment".utf8))
        let wrongRecipient = await store.submitText(key, confirmedRecipient: "weixin", using: ok)
        let wrongAccount = await store.submitText(key, confirmedRecipient: peer, using: foreign)
        let wrongFileRecipient = await store.sendFile(file, to: peer, confirmedRecipient: "weixin", using: ok)
        let wrongFileAccount = await store.sendFile(file, to: peer, confirmedRecipient: peer, using: foreign)
        precondition(!wrongRecipient && !wrongAccount && !wrongFileRecipient && !wrongFileAccount)
        precondition(ok.operations.isEmpty && foreign.operations.isEmpty)

        let sent = await store.submitText(key, confirmedRecipient: peer, using: ok)
        let sentFile = await store.sendFile(file, to: peer, confirmedRecipient: peer, using: ok)
        precondition(sent && sentFile && ok.operations.count == 2)
        precondition(store.chats.filter(\.isFileTransfer).count == 1 && store.history(peer).count == 2)
        precondition(store.pickableConversations(peer, scope: .all, excluding: []).map(\.id) == [peer])

        let reopened = DemoStore(liveAccount: account, disk: disk)
        let repeatText = await reopened.submitText(key, confirmedRecipient: peer, using: ok)
        precondition(!repeatText && ok.operations.count == 2)
        let sealedForAnother = DemoStore(liveAccount: foreign.account, disk: disk)
        precondition(sealedForAnother.fileTransferConversation == nil && !sealedForAnother.canMessageIdentity(peer))
        precondition(sealedForAnother.history(peer).isEmpty)
        print("File Transfer checks passed: first-use routing, exact recipient, account isolation, text/file custody, duplicate fence.")
    }
}
