import Foundation

struct DirectPhoneRouteCoverage: OptionSet, Sendable {
    let rawValue: UInt32

    static let valid = Self(rawValue: UInt32(XM_DIRECT_ROUTE_VALID))
    static let avatar = Self(rawValue: UInt32(XM_DIRECT_ROUTE_AVATAR))
    static let sticker = Self(rawValue: UInt32(XM_DIRECT_ROUTE_STICKER))
    static let wecom = Self(rawValue: UInt32(XM_DIRECT_ROUTE_WECOM))
    static let channelsCover = Self(rawValue: UInt32(XM_DIRECT_ROUTE_CHANNELS_COVER))
    static let shortIPv6 = Self(rawValue: UInt32(XM_DIRECT_ROUTE_SHORT_IPV6))
    static let longIPv6 = Self(rawValue: UInt32(XM_DIRECT_ROUTE_LONG_IPV6))

    init(rawValue: UInt32) { self.rawValue = rawValue }

    init?(_ profile: Data) {
        guard (1...16_384).contains(profile.count) else { return nil }
        let flags = profile.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return xm_session_direct_route_coverage(bytes.baseAddress, bytes.count)
        }
        self.init(rawValue: flags)
        guard contains(.valid) else { return nil }
    }
}

struct DirectRouteProbe: Decodable, Sendable {
    let kind: String
    let short: Bool
    let long: Bool

    static func check(profile: Data) throws -> Self {
        let reply = profile.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return xm_session_probe_direct_routes(bytes.baseAddress, bytes.count)
        }
        defer { xm_session_reply_free(reply) }
        guard let bytes = reply.bytes, (1...512).contains(reply.len),
              let result = try? JSONDecoder().decode(Self.self, from: Data(bytes: bytes, count: reply.len)),
              result.kind == "direct_route_probe"
        else { throw DirectPhoneProfile.Issue.unavailable }
        return result
    }
}

struct DirectPhoneProfile: Equatable, Sendable {
    static let deepSeekEndpoint = "https://api.deepseek.com/chat/completions"
    let data: Data
    let account: String
    let endpointCount: Int
    let routeCoverage: DirectPhoneRouteCoverage
    let deepSeekEnabled: Bool
    let webhookURL: String?

    private struct Identity: Decodable {
        struct Endpoint: Decodable { let host: String }
        let account: String
        let endpoints: [Endpoint]
        let summaryModelUrls: [String]?
        let keywordWebhookUrls: [String]?
    }

    init?(_ data: Data) {
        guard let routeCoverage = DirectPhoneRouteCoverage(data),
              let shape = try? JSONDecoder().decode(Identity.self, from: data) else { return nil }
        self.data = data
        account = shape.account
        endpointCount = shape.endpoints.count
        self.routeCoverage = routeCoverage
        deepSeekEnabled = shape.summaryModelUrls == [Self.deepSeekEndpoint]
        webhookURL = shape.keywordWebhookUrls?.first
    }

    static func accountID(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(value.utf8.count), value.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }) else { return nil }
        return value
    }

    enum Issue: Error {
        case invalidAccount, unavailable, storageChanged, invalidProfile, existingAccount
        case pairing(String)
    }

    /// DNS only, never a QR or session request. Called on a worker.
    static func prepare(_ account: String) throws -> Self {
        guard accountID(account) == account else { throw Issue.invalidAccount }
        let bytes = Array(account.utf8)
        let reply = bytes.withUnsafeBufferPointer { xm_session_prepare_direct_profile($0.baseAddress, $0.count) }
        let profile = try parse(reply)
        guard profile.account == account else { throw Issue.invalidProfile }
        return profile
    }

    /// A transient route and device, not a configured account or vault slot.
    static func prepareDiscovery() throws -> Self {
        try parse(xm_session_prepare_direct_discovery())
    }

    /// DNS only. The device identity must be carried forward unchanged.
    func refreshAddresses() throws -> Self {
        let reply = data.withUnsafeBytes { value in
            let bytes = value.bindMemory(to: UInt8.self)
            return xm_session_refresh_direct_profile(bytes.baseAddress, bytes.count)
        }
        let profile = try Self.parse(reply)
        guard profile.matchesIdentity(self) else { throw Issue.invalidProfile }
        return profile
    }

    /// Optional external service; unlike the default setup this resolves only
    /// the named provider. It does not test the API or touch Keychain.
    func settingDeepSeek(enabled: Bool) throws -> Self {
        let reply = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return xm_session_set_direct_deepseek(bytes.baseAddress, bytes.count, enabled ? 1 : 0)
        }
        let updated = try Self.parse(reply)
        guard updated.matchesIdentity(self), updated.deepSeekEnabled == enabled else { throw Issue.invalidProfile }
        return updated
    }

    static func validWebhookURL(_ url: String) -> Bool {
        guard KeywordWebhookTarget.valid(url) else { return false }
        return Array(url.utf8).withUnsafeBufferPointer {
            xm_session_is_direct_webhook_url($0.baseAddress, $0.count) == 1
        }
    }

    func settingWebhook(_ url: String?) throws -> Self {
        if let url, !Self.validWebhookURL(url) { throw Issue.invalidProfile }
        let target = Array((url ?? "").utf8)
        let reply = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return target.withUnsafeBufferPointer {
                xm_session_set_direct_webhook(bytes.baseAddress, bytes.count, $0.baseAddress, $0.count)
            }
        }
        let updated = try Self.parse(reply)
        guard updated.matchesIdentity(self), updated.webhookURL == url else { throw Issue.invalidProfile }
        return updated
    }

    func matchesIdentity(_ other: Self) -> Bool {
        data.withUnsafeBytes { a in
            other.data.withUnsafeBytes { b in
                let route = a.bindMemory(to: UInt8.self), vault = b.bindMemory(to: UInt8.self)
                return xm_session_direct_profiles_match(route.baseAddress, route.count, vault.baseAddress, vault.count) == 1
            }
        }
    }

    private static func parse(_ reply: XMNativeReply) throws -> Self {
        defer { xm_session_reply_free(reply) }
        struct Envelope: Decodable { let kind: String; let profile: Data? }
        guard let buffer = reply.bytes, (1...24_576).contains(reply.len),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(bytes: buffer, count: reply.len)),
              envelope.kind == "direct_profile", let data = envelope.profile
        else { throw Issue.unavailable }
        guard let profile = Self(data) else { throw Issue.invalidProfile }
        return profile
    }
}

/// Keep the exact bytes that originally located the Keychain slot. A phone
/// route update replaces only the transport profile. This file has no secrets.
struct DirectPhoneRoute: Equatable, Sendable {
    let active: DirectPhoneProfile
    let vaultBinding: DirectPhoneProfile

    private struct FileShape: Codable {
        var version = 1
        let active: Data
        let vaultBinding: Data
    }

    init(new profile: DirectPhoneProfile) {
        active = profile
        vaultBinding = profile
    }

    private init(active: DirectPhoneProfile, vaultBinding: DirectPhoneProfile) {
        self.active = active
        self.vaultBinding = vaultBinding
    }

    init(stored: Data) throws {
        guard (1...49_152).contains(stored.count) else { throw DirectPhoneProfile.Issue.invalidProfile }
        if let legacy = DirectPhoneProfile(stored) {
            self.init(new: legacy)
            return
        }
        let contents = try JSONDecoder().decode(FileShape.self, from: stored)
        guard contents.version == 1, let active = DirectPhoneProfile(contents.active),
              let vault = DirectPhoneProfile(contents.vaultBinding), active.matchesIdentity(vault)
        else { throw DirectPhoneProfile.Issue.invalidProfile }
        self.init(active: active, vaultBinding: vault)
    }

    func updating(_ route: DirectPhoneProfile) throws -> Self {
        guard route.matchesIdentity(vaultBinding) else { throw DirectPhoneProfile.Issue.invalidProfile }
        return Self(active: route, vaultBinding: vaultBinding)
    }

    func encoded() throws -> Data {
        try JSONEncoder().encode(FileShape(active: active.data, vaultBinding: vaultBinding.data))
    }

}

/// One protected file makes the selected account and its catalogue an atomic
/// change. Legacy installs keep the original profile bytes used by Keychain.
struct DirectPhoneAccountEntry: Identifiable, Equatable {
    let id: String
    let alias: String?
    var title: String { alias ?? id }
}

struct DirectPhoneRoutes: Equatable {
    static let maxAccounts = 8
    private static let maxStorageBytes = 560_000

    private(set) var routes: [DirectPhoneRoute] = []
    private(set) var selectedAccount: String?
    private(set) var aliases: [String: String] = [:]
    var accounts: [String] { routes.map { $0.active.account } }
    var entries: [DirectPhoneAccountEntry] { accounts.map { .init(id: $0, alias: aliases[$0]) } }
    var active: DirectPhoneRoute? { routes.first { $0.active.account == selectedAccount } }

    private struct Document: Codable {
        let version: Int
        let selectedAccount: String?
        let routes: [Data]
        let aliases: [String: String]?
    }

    init(stored: Data?) throws {
        guard let stored else { return }
        guard (1...Self.maxStorageBytes).contains(stored.count)
        else { throw DirectPhoneProfile.Issue.invalidProfile }
        if let legacy = try? DirectPhoneRoute(stored: stored) {
            routes = [legacy]
            selectedAccount = legacy.active.account
            return
        }
        let document = try JSONDecoder().decode(Document.self, from: stored)
        guard document.version == 2, document.routes.count <= Self.maxAccounts else {
            throw DirectPhoneProfile.Issue.invalidProfile
        }
        routes = try document.routes.map(DirectPhoneRoute.init(stored:))
        selectedAccount = document.selectedAccount
        aliases = document.aliases ?? [:]
        let identities = accounts
        guard Set(identities.map { $0.lowercased() }).count == identities.count,
              aliases.allSatisfy({ identities.contains($0.key) && Self.validAlias($0.value) && !$0.value.isEmpty }),
              identities.isEmpty ? selectedAccount == nil : active != nil else {
            throw DirectPhoneProfile.Issue.invalidProfile
        }
    }

    private func encoded() throws -> Data {
        let data = try JSONEncoder().encode(Document(version: 2, selectedAccount: selectedAccount,
                                                     routes: try routes.map { try $0.encoded() },
                                                     aliases: aliases.isEmpty ? nil : aliases))
        guard data.count <= Self.maxStorageBytes else { throw DirectPhoneProfile.Issue.invalidProfile }
        return data
    }

    static func load(from disk: any InboxPersistence) throws -> Self {
        try Self(stored: disk.load())
    }

    func save(to disk: any InboxPersistence, replacing expected: Self) throws {
        guard try Self.load(from: disk) == expected else { throw DirectPhoneProfile.Issue.storageChanged }
        try disk.save(encoded())
    }

    func adding(_ route: DirectPhoneRoute, expected: DirectPhoneRoute?) throws -> Self {
        guard active == expected, routes.count < Self.maxAccounts else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        if accounts.contains(where: { $0.lowercased() == route.active.account.lowercased() }) {
            throw DirectPhoneProfile.Issue.existingAccount
        }
        var next = self
        next.routes.append(route)
        next.selectedAccount = route.active.account
        return next
    }

    func selecting(_ account: String, expected: DirectPhoneRoute) throws -> Self {
        guard active == expected, account != selectedAccount, accounts.contains(account) else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        var next = self
        next.selectedAccount = account
        return next
    }

    func replacing(_ route: DirectPhoneRoute, expected: DirectPhoneRoute) throws -> Self {
        guard active == expected, let position = routes.firstIndex(of: expected),
              route.vaultBinding == expected.vaultBinding, route.active.account == expected.active.account
        else { throw DirectPhoneProfile.Issue.storageChanged }
        var next = self
        next.routes[position] = route
        return next
    }

    static func normalizedAlias(_ input: String) -> String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validAlias(_ value: String) -> Bool {
        value.utf8.count <= 128 && value.count <= 32 && value == normalizedAlias(value) &&
            value.unicodeScalars.allSatisfy { scalar in
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator: return false
                default:
                    let code = scalar.value
                    return ![0x061C, 0x200E, 0x200F].contains(code) &&
                        !(0x202A...0x202E).contains(code) && !(0x2066...0x2069).contains(code)
                }
            }
    }

    func renaming(_ entry: DirectPhoneAccountEntry, to input: String) throws -> Self {
        guard entries.contains(entry) else { throw DirectPhoneProfile.Issue.storageChanged }
        let label = Self.normalizedAlias(input)
        guard Self.validAlias(label) else { throw DirectPhoneProfile.Issue.invalidProfile }
        var next = self
        next.aliases[entry.id] = label.isEmpty ? nil : label
        return next
    }

    func removing(expected: DirectPhoneRoute) throws -> Self {
        guard active == expected else { throw DirectPhoneProfile.Issue.storageChanged }
        var next = self
        next.routes.removeAll { $0 == expected }
        next.aliases.removeValue(forKey: expected.active.account)
        next.selectedAccount = next.routes.first?.active.account
        return next
    }

    #if os(iOS)
    static func appStorage() throws -> DiskInbox {
        let directory = try DiskInbox.appSupport().url.deletingLastPathComponent()
        return .init(url: directory.appendingPathComponent("phone-direct-profile-v1.json"))
    }

    static func load() throws -> Self { try load(from: appStorage()) }
    #endif
}

#if os(iOS)
import SwiftUI
import UIKit

@MainActor
struct DirectPhoneAccountsPanel: View {
    let workspace: NativeWorkspace
    let accounts: [DirectPhoneAccountEntry]
    let add: () -> Void
    let select: (String) -> Void
    let rename: (DirectPhoneAccountEntry, String) throws -> Void
    @Environment(\.scenePhase) private var scene
    @State private var target: String?
    @State private var confirm = false
    @State private var editing: DirectPhoneAccountEntry?
    @State private var alias = ""
    @State private var aliasError = false
    @State private var confirmRouteProbe = false
    @State private var routeProbeRequest: UUID?
    @State private var routeProbeResult: DirectRouteProbe?
    @State private var routeProbeFailed = false

    private var canChange: Bool { scene == .active && workspace.canRemovePhoneSetup }
    private var canRename: Bool { scene == .active && workspace.canRenamePhoneAccount }

    var body: some View {
        Form {
            if scene == .active {
                Section {
                    let current = accounts.first { $0.id == workspace.account }
                    if let current {
                        accountRow(current, symbol: "person.crop.circle.fill")
                        Button { edit(current) } label: {
                            Label("编辑本机备注", systemImage: "pencil")
                        }
                        .disabled(!canRename)
                    } else {
                        LabeledContent("当前账号", value: workspace.account)
                    }
                    if workspace.accountDisplayName != workspace.account {
                        LabeledContent("微信昵称", value: workspace.accountDisplayName)
                    }
                    LabeledContent("连接状态", value: workspace.phase.title)
                    if let coverage = workspace.directRouteCoverage {
                        DirectPhoneRouteCoverageDetails(coverage: coverage)
                    }
                } header: {
                    Text("当前账号")
                }
                Section {
                    if routeProbeRequest != nil {
                        ProgressView("正在检查直连地址…")
                    } else {
                        Button { confirmRouteProbe = true } label: {
                            Label("检查直连地址", systemImage: "network")
                        }
                        .disabled(!canChange)
                    }
                    if let result = routeProbeResult {
                        LabeledContent("登录与同步", value: routeProbeLabel(result.short))
                        LabeledContent("前台实时收信", value: routeProbeLabel(result.long))
                    } else if routeProbeFailed {
                        Text("无法完成地址检查。").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("仅检查当前网络能否建立 TCP 连接，不验证微信登录。请先断开授权连接。")
                }
                Section {
                    let others = accounts.filter { $0.id != workspace.account }
                    if others.isEmpty {
                        Text("尚未添加其他账号").foregroundStyle(.secondary)
                    }
                    ForEach(others) { account in
                        HStack(spacing: 12) {
                            Button {
                                target = account.id
                                confirm = true
                            } label: {
                                accountRow(account, symbol: "person.crop.circle")
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("切换直连账号")
                            .disabled(!canChange)
                            Button { edit(account) } label: {
                                Image(systemName: "pencil").frame(width: 44, height: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text(String(localized: "auth.account.label.edit", defaultValue: "编辑 \(account.title) 的本机备注")))
                            .disabled(!canRename)
                        }
                    }
                } header: {
                    Text("其他账号")
                } footer: {
                    Text(canChange
                         ? String(localized: "切换只选择本机账号，不会登录。接下来可以手动恢复授权或扫码。")
                         : String(localized: "请先在「授权连接」中断开当前连接，或等正在进行的操作结束。"))
                }
                Section {
                    Button(action: add) { Label("添加直连账号", systemImage: "person.badge.plus") }
                        .disabled(!canChange || accounts.count >= DirectPhoneRoutes.maxAccounts)
                } footer: {
                    Text(String(localized: "auth.accounts.limit", defaultValue: "最多保存 \(DirectPhoneRoutes.maxAccounts) 个账号，同时只连接一个。各账号的聊天和授权分别保存在本机。"))
                }
            } else {
                ContentUnavailableView("暂不可查看账号", systemImage: "lock")
            }
        }
        .navigationTitle("直连账号")
        .navigationBarTitleDisplayMode(.inline)
        .alert("检查已固定的微信地址？", isPresented: $confirmRouteProbe) {
            Button("开始检查") {
                guard canChange, routeProbeRequest == nil else { return }
                routeProbeResult = nil
                routeProbeFailed = false
                routeProbeRequest = UUID()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅尝试连接两个已固定的微信地址各一次。不发送账号或消息，不修改配置。")
        }
        .alert("切换直连账号？", isPresented: $confirm, presenting: target) { account in
            Button("切换账号") {
                target = nil
                if canChange, accounts.contains(where: { $0.id == account }) { select(account) }
            }
            Button("取消", role: .cancel) { target = nil }
        } message: { account in
            if let entry = accounts.first(where: { $0.id == account }), entry.title != account {
                Text(String(localized: "auth.account.switch.label", defaultValue: "切换至「\(entry.title)」（\(account)）。不会自动恢复授权或登录。"))
            } else {
                Text(String(localized: "auth.account.switch.id", defaultValue: "切换至 \(account)。不会自动恢复授权或登录。"))
            }
        }
        .sheet(item: $editing) { entry in
            NavigationStack {
                Form {
                    Section {
                        LabeledContent("账号标识", value: entry.id)
                        TextField("例如：工作号", text: $alias)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text("仅在这台 iPhone 上显示。最多 32 个字，留空则移除备注。不会修改微信昵称。")
                    }
                    if aliasError {
                        Text("未能保存。请关闭后重新打开，核对这条账号记录。")
                            .foregroundStyle(.red)
                    }
                }
                .navigationTitle("编辑本机备注")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { editing = nil } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            guard canRename, editing == entry else { return }
                            do { try rename(entry, alias); editing = nil }
                            catch { aliasError = true }
                        }
                        .disabled(!canRename || !DirectPhoneRoutes.validAlias(DirectPhoneRoutes.normalizedAlias(alias)) ||
                                  DirectPhoneRoutes.normalizedAlias(alias) == (entry.alias ?? ""))
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: scene) { _, phase in
            if phase == .background { confirm = false; target = nil; editing = nil; alias = "" }
            if phase != .active { clearRouteProbe() }
        }
        .onDisappear { clearRouteProbe() }
        .task(id: routeProbeRequest) {
            guard let request = routeProbeRequest, !Task.isCancelled else { return }
            let result = try? await workspace.probePhoneRoutes()
            guard routeProbeRequest == request, scene == .active, !Task.isCancelled else { return }
            routeProbeResult = result
            routeProbeFailed = result == nil
            routeProbeRequest = nil
        }
    }

    private func routeProbeLabel(_ reachable: Bool) -> String {
        reachable ? String(localized: "TCP 已连通") : String(localized: "未能建立 TCP 连接")
    }

    private func clearRouteProbe() {
        confirmRouteProbe = false
        routeProbeRequest = nil
        routeProbeResult = nil
        routeProbeFailed = false
    }

    private func edit(_ entry: DirectPhoneAccountEntry) {
        guard canRename, accounts.contains(entry) else { return }
        alias = entry.alias ?? ""
        aliasError = false
        editing = entry
    }

    private func accountRow(_ entry: DirectPhoneAccountEntry, symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if entry.title != entry.id {
                    Text(verbatim: entry.title).font(.subheadline.weight(.semibold))
                }
                Text(verbatim: entry.id).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct DirectWebhookSetupPanel: View {
    let workspace: NativeWorkspace
    let apply: (String?) async throws -> Void
    @Environment(\.scenePhase) private var scene
    @State private var draft = ""
    @State private var review = false
    @State private var proposal: Proposal?
    @State private var updating = false
    @State private var failed = false

    private struct Proposal: Equatable { let target: String? }
    private var available: Bool { scene == .active && workspace.canRemovePhoneSetup && !updating }
    private var url: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var current: String? { workspace.keywordWebhookURLs.first }

    var body: some View {
        Form {
            Section {
                if let current {
                    Text(verbatim: current).font(.footnote.monospaced()).textSelection(.enabled)
                } else {
                    Text("尚未设置").foregroundStyle(.secondary)
                }
            } header: { Text("当前接收地址") }
            Section {
                TextField("https://hooks.example.com/inbox", text: $draft)
                    .keyboardType(.URL).textContentType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(!available)
                Button(url == current ? "重新解析地址" : "核对并准备地址") {
                    propose(.init(target: url))
                }
                .disabled(!available || !DirectPhoneProfile.validWebhookURL(url))
            } footer: {
                Text("仅支持公网 HTTPS 域名和明确路径，不可带端口、参数或登录信息。不要在地址中填写密钥。准备地址只查询 DNS，不会发送数据。")
            }
            if current != nil {
                Button("移除接收地址", role: .destructive) { propose(.init(target: nil)) }
                    .disabled(!available)
            }
            if updating {
                ProgressView("正在保存接收地址…")
            } else if !available {
                Label("请先断开微信连接", systemImage: "lock").foregroundStyle(.secondary)
            }
            if failed {
                Text("未能更新。请检查域名是否可解析到公网地址，或稍后再试。现有设置未更改。")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Webhook 接收地址")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if draft.isEmpty { draft = current ?? "" } }
        .onChange(of: scene) {
            if scene == .background { proposal = nil; review = false; draft = "" }
        }
        .alert("确认 Webhook 接收地址？", isPresented: $review, presenting: proposal) { item in
            Button(item.target == nil ? "移除" : "确认并准备", role: item.target == nil ? .destructive : nil) {
                save(item)
            }
            Button("取消", role: .cancel) { proposal = nil }
        } message: { item in
            Text(item.target.map { "接收端：\($0)\n旧规则不会自动投递。连接微信后，请在关键词转发里重新授权。" }
                 ?? "停止向原地址投递，保留本机记录和微信收件人。")
        }
    }

    private func propose(_ item: Proposal) {
        guard available else { return }
        proposal = item
        review = true
    }

    private func save(_ item: Proposal) {
        guard available, proposal == item, item.target.map({ $0 == url && DirectPhoneProfile.validWebhookURL($0) }) ?? (current != nil)
        else { return }
        proposal = nil
        failed = false
        updating = true
        Task {
            defer { updating = false }
            do { try await apply(item.target) }
            catch { if scene == .active { failed = true } }
        }
    }
}

private struct DirectPhoneRouteCoverageDetails: View {
    let coverage: DirectPhoneRouteCoverage

    var body: some View {
        DisclosureGroup("直连地址覆盖") {
            LabeledContent {
                family(.shortIPv6)
            } label: {
                Text("登录与同步")
            }
            LabeledContent {
                family(.longIPv6)
            } label: {
                Text("前台实时收信")
            }
            row("联系人头像", .avatar)
            row("表情资源", .sticker)
            row("企业微信媒体", .wecom)
            row("视频号封面", .channelsCover)
            Text("这里只检查配置中已固定的地址，不验证网络或登录。可选地址缺失不影响发起扫码；未列出的媒体可能使用连接后下发的地址。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func family(_ ipv6: DirectPhoneRouteCoverage) -> some View {
        Text(verbatim: coverage.contains(ipv6) ? "IPv6" : "IPv4")
    }

    private func row(_ title: LocalizedStringKey, _ flag: DirectPhoneRouteCoverage) -> some View {
        LabeledContent(title, value: coverage.contains(flag)
                       ? String(localized: "有已固定地址") : String(localized: "暂无固定地址"))
    }
}

@MainActor
struct DirectPhoneSetupPanel: View {
    let previous: NativeWorkspace?
    let permitted: () -> Bool
    let install: (NativeWorkspace) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var workspace: NativeWorkspace?
    @State private var flow: Task<Void, Never>?
    @State private var attempt = UUID()
    @State private var started = false
    @State private var preparing = false
    @State private var scannerIP = ""
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if preparing {
                        ProgressView("正在准备微信直连…")
                    } else if let workspace {
                        switch workspace.phase {
                        case .requesting:
                            ProgressView("正在获取二维码…")
                        case .waiting:
                            if let window = workspace.pairingWindow {
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    let left = window.secondsLeft()
                                    if left > 0, let qr = workspace.qr, let image = UIImage(data: qr) {
                                        Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                                            .frame(maxWidth: 230).padding(12)
                                            .background(.white, in: RoundedRectangle(cornerRadius: 12))
                                            .frame(maxWidth: .infinity).accessibilityLabel("微信授权二维码")
                                    }
                                    if left > 0 {
                                        LabeledContent("二维码有效至", value: String(localized: "auth.qr.seconds", defaultValue: "\(left) 秒"))
                                            .monospacedDigit()
                                    }
                                }
                            }
                        case .scanned:
                            ProgressView("请在扫码设备的微信中确认")
                            if workspace.pairingLANStatus == "waiting_for_phone" {
                                Text("正在等待扫码设备完成局域网确认。")
                            }
                        case .approved, .finishing:
                            ProgressView("正在保存已授权的账号…")
                        case .failed(let reason):
                            if failure == nil { Text(verbatim: reason).foregroundStyle(.secondary) }
                            retryButton
                        case .idle:
                            retryButton
                        case .closing:
                            ProgressView("正在关闭上次授权…")
                        default:
                            EmptyView()
                        }
                    } else if started {
                        retryButton
                    } else {
                        ProgressView("正在准备微信直连…")
                    }
                    if let failure { Text(verbatim: failure).foregroundStyle(.secondary) }
                } footer: {
                    Text("用另一台已登录的设备打开微信扫一扫并确认。小而美会识别微信返回的账号，不需要输入 wxid，也不需要电脑常驻。")
                }
                if workspace?.phase != .scanned && workspace?.phase != .approved && workspace?.phase != .finishing {
                    Section {
                        DisclosureGroup("局域网扫码选项") {
                            TextField("扫码设备的 Wi-Fi IPv4 地址", text: $scannerIP)
                                .keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            Button("用局域网确认重新扫码") {
                                if let peer = lanCandidate { start(lan: peer) }
                            }
                            .disabled(scenePhase != .active || flow != nil || lanCandidate == nil)
                            Text("仅在微信要求局域网确认时使用。两台设备应连接可信的同一 Wi-Fi。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("添加微信账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { invalidate(); dismiss() }
                }
            }
        }
        .task(id: workspace?.activePairingPollID) {
            guard let workspace, let id = workspace.activePairingPollID else { return }
            await workspace.followPairing(id)
        }
        .onChange(of: workspace?.phase) { _, _ in finishIfReady() }
        .onChange(of: scenePhase, initial: true) { _, phase in
            workspace?.setForeground(phase == .active, suspendingScene: phase != .active)
            if phase == .background { workspace?.enteredBackground() }
            if phase == .active {
                if !started { start() }
                finishIfReady()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            workspace?.protectedDataWillLock()
        }
        .onDisappear {
            if UIApplication.shared.applicationState == .active { invalidate() }
        }
    }

    private var lanCandidate: NativePairingLAN? {
        NativePairingLAN.current(scanner: scannerIP.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var retryButton: some View {
        Button("重新获取二维码") { start() }.disabled(flow != nil || scenePhase != .active)
    }

    private func invalidate() {
        attempt = UUID()
        flow?.cancel()
        flow = nil
        workspace?.close()
        workspace = nil
        preparing = false
    }

    private func start(lan: NativePairingLAN? = nil) {
        guard flow == nil, permitted(), scenePhase == .active, UIApplication.shared.isProtectedDataAvailable else { return }
        invalidate()
        let ticket = attempt
        started = true
        preparing = true
        failure = nil
        flow = Task {
            defer { if attempt == ticket { flow = nil } }
            let route = await Task.detached(priority: .userInitiated) { try? DirectPhoneProfile.prepareDiscovery() }.value
            guard attempt == ticket, !Task.isCancelled, permitted() else { return }
            preparing = false
            guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable else {
                started = false
                return
            }
            guard let route, let pending = try? NativeWorkspace.discoveryWorkspace(route) else {
                failure = String(localized: "无法准备微信直连，请检查网络后重试。")
                return
            }
            workspace = pending
            pending.setForeground(true)
            await pending.begin(lan: lan, startedOnPhone: true)
        }
    }

    private func finishIfReady() {
        guard flow == nil, permitted(), scenePhase == .active,
              let pending = workspace, pending.phase == .approved, !pending.checking else { return }
        let ticket = attempt
        flow = Task {
            defer { if attempt == ticket { flow = nil } }
            do {
                let next = try await pending.finishPhoneDiscovery(replacing: previous) {
                    permitted() && attempt == ticket && workspace === pending && scenePhase == .active
                }
                install(next)
                dismiss()
            } catch {
                guard attempt == ticket, !Task.isCancelled else { return }
                switch error {
                case DirectPhoneProfile.Issue.existingAccount:
                    failure = String(localized: "这个微信账号已添加，请在「直连账号」中选择它。原授权和聊天记录未改动。")
                case DirectPhoneProfile.Issue.pairing(let message):
                    failure = message
                default:
                    failure = String(localized: "未能保存新账号，请重新扫码。已有账号未改动。")
                }
                pending.close()
            }
        }
    }
}
#endif
