import CryptoKit
import Foundation
#if os(iOS)
import Security
import SwiftUI
#endif

struct LocalChatDestination: Codable, Equatable {
    enum Kind: String, Codable { case conversation, message, media }
    let account: String
    let thread: String
    let kind: Kind
    let messageID: String?

    var key: MessageKey? { messageID.map { .init(threadID: thread, serverOrLocalID: $0) } }

    var isValid: Bool {
        guard DirectoryCache.validID(account), account.utf8.count <= 256, DirectoryCache.validID(thread) else { return false }
        switch kind {
        case .conversation: return messageID == nil
        case .message, .media: return TextDelivery.validServerID(messageID)
        }
    }

    func resolve(in store: DemoStore) -> Chat? {
        guard isValid, store.hasOpenLiveInbox, store.snapshot.account == account,
              store.canReadLocalThread(thread) else { return nil }
        if let key {
            guard store.localReadMessage(key, thread: thread) != nil, !store.isRecalled(key),
                  kind != .media || store.conversationGalleryEntry(for: key, in: thread, allowChannels: true) != nil
            else { return nil }
        }
        return store.chats.first { $0.id == thread } ??
            store.directoryMatches(thread, includeFileTransfer: true).first { $0.id == thread }
    }
}

/// Device-only ciphertext, not a URL-access token or an account switch.
struct LocalChatLink: Equatable {
    private static let prefix = "xiaomei-local://link/v1/"
    private static let context = Data(prefix.utf8)
    private static let tokenLimit = 2048
    let url: URL
    private let sealed: Data

    init?(pasted: String) {
        guard pasted.utf8.count <= Self.prefix.utf8.count + Self.tokenLimit + 32,
              let url = URL(string: pasted.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(url)
    }

    init?(_ incoming: URL) {
        let raw = incoming.absoluteString
        guard raw.hasPrefix(Self.prefix), raw.utf8.count <= Self.prefix.utf8.count + Self.tokenLimit else { return nil }
        let token = String(raw.dropFirst(Self.prefix.count))
        guard !token.isEmpty, token.utf8.allSatisfy(Self.tokenByte) else { return nil }
        let base64 = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - base64.utf8.count % 4) % 4
        guard let bytes = Data(base64Encoded: base64 + String(repeating: "=", count: padding)),
              bytes.count > 28, Self.encode(bytes) == token else { return nil }
        url = incoming
        sealed = bytes
    }

    static func seal(_ destination: LocalChatDestination, key: SymmetricKey) -> Self? {
        guard destination.isValid, let data = try? JSONEncoder().encode(destination),
              let box = try? AES.GCM.seal(data, using: key, authenticating: context),
              let combined = box.combined, let url = URL(string: prefix + encode(combined)) else { return nil }
        return Self(url)
    }

    func open(key: SymmetricKey) -> LocalChatDestination? {
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plaintext = try? AES.GCM.open(box, using: key, authenticating: Self.context),
              let result = try? JSONDecoder().decode(LocalChatDestination.self, from: plaintext),
              result.isValid else { return nil }
        return result
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func tokenByte(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) || value == 45 || value == 95
    }
}

#if os(iOS)
enum LocalChatLinkKey {
    /// Resolve never creates a key, and a failed Keychain read never overwrites it.
    @MainActor static func get(creating: Bool) -> SymmetricKey? {
        guard let service = Bundle.main.bundleIdentifier else { return nil }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service + ".local-chat-link",
            kSecAttrAccount as String: "v1",
            kSecAttrSynchronizable as String: false
        ]
        var search = item
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        func read() -> (OSStatus, SymmetricKey?) {
            var result: CFTypeRef?
            let status = SecItemCopyMatching(search as CFDictionary, &result)
            guard status == errSecSuccess, let value = result as? Data, value.count == 32 else { return (status, nil) }
            return (status, SymmetricKey(data: value))
        }
        let (status, existing) = read()
        guard status == errSecItemNotFound, creating else { return existing }
        let key = SymmetricKey(size: .bits256)
        var addition = item
        addition[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        addition[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let saved = SecItemAdd(addition as CFDictionary, nil)
        if saved == errSecSuccess { return key }
        return saved == errSecDuplicateItem ? read().1 : nil
    }
}

@MainActor
struct LocalChatLinkEntry: View {
    let review: (LocalChatLink) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var input = ""

    private var link: LocalChatLink? { LocalChatLink(pasted: input) }

    var body: some View {
        Form {
            Section {
                TextField("xiaomei-local://…", text: $input, axis: .vertical)
                    .lineLimit(2...5)
                    .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .accessibilityLabel("本机聊天链接")
                if !input.isEmpty, link == nil {
                    Text("无法识别链接。请粘贴完整的小而美本机链接。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("小而美不会自动读取剪贴板。只支持在这台 iPhone 生成的链接，不会自动登录或切换账号。")
            }
            Button("核对本机链接") {
                guard scene == .active, let link else { return }
                review(link)
                input = ""
                dismiss()
            }
            .disabled(link == nil || scene != .active)
        }
        .navigationTitle("粘贴本机链接")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scene) { if scene == .background { input = "" } }
    }
}
#endif
