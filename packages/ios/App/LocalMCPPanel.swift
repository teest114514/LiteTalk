import CoreFoundation
import Foundation
import Network
import Observation
import Security

@MainActor
@Observable
final class LocalMCPListener {
    enum Mode {
        case loopback
        case lan(address: String, identity: SecIdentity)

        var host: String {
            switch self { case .loopback: "127.0.0.1"; case .lan(let address, _): address }
        }
        var scheme: String { if case .loopback = self { "http" } else { "https" } }
        func accepts(_ endpoint: NWEndpoint) -> Bool {
            guard case .hostPort(let host, _) = endpoint, case .ipv4(let ip) = host else { return false }
            switch self {
            case .loopback: return ip.debugDescription == "127.0.0.1"
            case .lan: return LocalMCPHTTP.privateIPv4(ip.debugDescription)
            }
        }
    }

    enum Issue: Error { case configuration, token, stopped }
    enum Status: Equatable { case stopped, starting, ready, failed }
    private(set) var status: Status = .stopped
    private(set) var endpoint: String?
    private(set) var token: String?
    private(set) var expiresAt: Date?
    private(set) var approvalQueue: LocalMCPRequests?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var sockets: [UUID: NWConnection] = [:]
    @ObservationIgnored private var responseTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var service: (any LocalMCPResponder)?
    @ObservationIgnored private var allowed: (() -> Bool)?
    @ObservationIgnored private var expiry: ContinuousClock.Instant?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var recentRequests: [ContinuousClock.Instant] = []

    func start(mode: Mode, service: any LocalMCPResponder, permitted: @escaping () -> Bool) throws {
        stop()
        guard permitted() else { throw Issue.stopped }
        let parameters: NWParameters
        switch mode {
        case .loopback:
            parameters = .tcp
        case .lan(let ip, let identity):
            guard LocalMCPHTTP.privateIPv4(ip), let local = sec_identity_create(identity) else { throw Issue.configuration }
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
            parameters = .init(tls: tls, tcp: NWProtocolTCP.Options())
            parameters.requiredInterfaceType = .wifi
        }
        guard let ip = IPv4Address(mode.host) else { throw Issue.configuration }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: .any)
        let server = try NWListener(using: parameters)
        let secret = try Self.makeToken()
        let newEpoch = UUID()
        epoch = newEpoch
        listener = server
        self.service = service
        approvalQueue = service.requests
        allowed = permitted
        status = .starting
        let deadline = ContinuousClock.now + .seconds(600)
        expiry = deadline
        expiresAt = .now.addingTimeInterval(600)
        token = secret
        server.stateUpdateHandler = { [weak self, weak server] state in
            Task { @MainActor in
                guard let self, let server, self.epoch == newEpoch else { return }
                switch state {
                case .ready:
                    guard self.current(newEpoch), let port = server.port, port.rawValue != 0 else {
                        self.stop(as: .failed); return
                    }
                    self.endpoint = "\(mode.scheme)://\(mode.host):\(port.rawValue)/mcp"
                    self.status = .ready
                case .failed, .waiting:
                    self.stop(as: .failed)
                case .cancelled:
                    self.stop()
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, let port = self.listener?.port, mode.accepts(connection.endpoint) else {
                    connection.cancel(); return
                }
                self.accept(connection, epoch: newEpoch, authority: "\(mode.host):\(port.rawValue)")
            }
        }
        expiryTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            if self?.epoch == newEpoch { self?.stop() }
        }
        server.start(queue: .main)
    }

    func stop(as next: Status = .stopped) {
        epoch = UUID()
        for task in responseTasks.values { task.cancel() }
        responseTasks.removeAll()
        service?.stop()
        service = nil
        approvalQueue = nil
        allowed = nil
        expiry = nil
        expiryTask?.cancel()
        expiryTask = nil
        listener?.cancel()
        listener = nil
        for socket in sockets.values { socket.cancel() }
        sockets.removeAll()
        recentRequests.removeAll()
        endpoint = nil
        token = nil
        expiresAt = nil
        status = next
    }

    private func current(_ epoch: UUID) -> Bool {
        self.epoch == epoch && (expiry.map { $0 > ContinuousClock.now } ?? false) && allowed?() == true
    }

    private static func makeToken() throws -> String {
        var random = [UInt8](repeating: 0, count: 32)
        let status = random.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard status == errSecSuccess else { throw Issue.token }
        return random.map { String(format: "%02x", $0) }.joined()
    }

    private func accept(_ connection: NWConnection, epoch: UUID, authority: String) {
        guard current(epoch), sockets.count < 6 else { connection.cancel(); return }
        let id = UUID()
        sockets[id] = connection
        connection.start(queue: .main)
        receive(id, epoch: epoch, authority: authority, accumulated: Data())
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.close(id)
        }
    }

    private func receive(_ id: UUID, epoch: UUID, authority: String, accumulated: Data) {
        guard let socket = sockets[id], current(epoch), let token else { close(id); return }
        socket.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, ended, error in
            Task { @MainActor in
                guard let self, error == nil, self.current(epoch), self.sockets[id] != nil
                else { self?.close(id); return }
                var bytes = accumulated
                if let data { bytes.append(data) }
                switch LocalMCPHTTP.read(bytes, authority: authority, token: token) {
                case .more:
                    if ended { self.close(id) }
                    else { self.receive(id, epoch: epoch, authority: authority, accumulated: bytes) }
                case .reject(let status):
                    self.send(LocalMCPHTTP.response(status), to: id, epoch: epoch)
                case .request(let body):
                    let now = ContinuousClock.now
                    self.recentRequests.removeAll { now - $0 > .seconds(60) }
                    guard self.recentRequests.count < 60 else {
                        self.send(LocalMCPHTTP.response(429), to: id, epoch: epoch); return
                    }
                    self.recentRequests.append(now)
                    self.respond(to: body, socket: id, epoch: epoch)
                }
            }
        }
    }

    private func respond(to body: Data, socket id: UUID, epoch: UUID) {
        guard current(epoch), sockets[id] != nil, responseTasks[id] == nil,
              let service else { close(id); return }
        responseTasks[id] = Task { [weak self, service] in
            let answer = await service.respondAsynchronously(to: body)
            guard !Task.isCancelled, let self, self.current(epoch), self.sockets[id] != nil else {
                self?.close(id)
                return
            }
            self.responseTasks.removeValue(forKey: id)
            self.send(LocalMCPHTTP.response(answer.status, body: answer.body), to: id, epoch: epoch)
        }
    }

    private func send(_ bytes: Data, to id: UUID, epoch: UUID) {
        guard current(epoch), let socket = sockets[id] else { close(id); return }
        socket.send(content: bytes, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(id) }
        })
    }

    private func close(_ id: UUID) {
        responseTasks.removeValue(forKey: id)?.cancel()
        sockets.removeValue(forKey: id)?.cancel()
    }
}

#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct LocalMCPPanel: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    let summaries: LocalScheduledSummary?
    @Environment(\.scenePhase) private var scene
    @State private var server = LocalMCPListener()
    @State private var threads: Set<String> = []
    @State private var mode = Mode.loopback
    @State private var ip = ""
    @State private var certificate: Data?
    @State private var password = ""
    @State private var importCertificate = false
    @State private var confirmed = false
    @State private var allowRequests = false
    @State private var allowGroupRosters = false
    @State private var allowCachedMedia = false
    @State private var allowWebLinks = false
    @State private var allowFriendRequests = false
    @State private var allowFriendDiscovery = false
    @State private var allowContacts = false
    @State private var allowSyncEvents = false
    @State private var allowTaskStatus = false
    @State private var allowQueuedCancellation = false
    @State private var allowReadUpdates = false
    @State private var allowThreadPreferences = false
    @State private var allowContactSettings = false
    @State private var allowGroupManagement = false
    @State private var allowGroupCreation = false
    @State private var allowVoiceActions = false
    @State private var allowSavedStickers = false
    @State private var allowStickerBytes = false
    @State private var allowDownloads = false
    @State private var allowFileSends = false
    @State private var allowImageSends = false
    @State private var allowVideoSends = false
    @State private var allowVoiceSends = false
    @State private var allowArchive = false
    @State private var allowArchiveLinks = false
    @State private var allowArchiveCached = false
    @State private var allowArchiveDownloads = false
    @State private var confirmedArchiveThreads: Set<String>?
    @State private var activeArchiveThreads: Set<String> = []
    @State private var savedStickers: LocalMCPSavedStickers?
    @State private var downloads: LocalMCPAttachmentDownloads?
    @State private var fileUploads: LocalMCPFileUploads?
    @State private var notice: String?

    private enum Mode: Hashable { case loopback, lan }
    private var ready: Bool {
        scene == .active && UIApplication.shared.isProtectedDataAvailable &&
            workspace.shortcutDraftScope(store: store) != nil
    }
    private var running: Bool { [.ready, .starting].contains(server.status) }
    private var canShareGroupRosters: Bool { threads.contains(where: GroupCreationDraft.validRoom) }

    var body: some View {
        Form {
            if ready {
                Section {
                    Picker("接入方式", selection: $mode) {
                        Text("本机调试").tag(Mode.loopback)
                        Text("局域网 HTTPS").tag(Mode.lan)
                    }
                    NavigationLink {
                        LocalConversationScopePicker(title: "允许读取的会话", store: store, workspace: workspace,
                                                     picks: $threads, maximum: 12)
                    } label: {
                        LabeledContent("授权会话", value: "\(threads.count) 个")
                    }
                    if !threads.isEmpty {
                        Toggle("允许回放所选会话的同步事件", isOn: $allowSyncEvents)
                        if allowSyncEvents {
                            Text("可读取消息和群聊的更新记录。客户端保存游标后，下次仍需获得相同会话的授权才能继续。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Toggle("允许查询所选会话的任务", isOn: $allowTaskStatus)
                        if allowTaskStatus {
                            Text("只分享发送回执和下载进度。不分享文件内容，也不会触发操作。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if canShareGroupRosters {
                        Toggle("允许读取本机群成员", isOn: $allowGroupRosters)
                        if allowGroupRosters {
                            Text("只读所选群聊已缓存的成员名称和角色，不含私人备注。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("允许读取小型缓存附件", isOn: $allowCachedMedia)
                    if allowCachedMedia {
                        Text("仅限所选会话的已校验副本，每份最多 96 KiB。原文件可能包含拍摄信息。不会发起下载。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("允许读取链接卡片地址", isOn: $allowWebLinks)
                    if allowWebLinks {
                        Text("只限所选会话的单条详情，包括引用链接。完整地址可能包含私密路径或查询参数；不会替你打开链接。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("允许读取本机好友申请", isOn: $allowFriendRequests)
                    if allowFriendRequests {
                        Text("包括已同步到本机的账号和验证消息；不限于已选会话。不会读取通讯录或验证凭据。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("允许读取本机微信联系人", isOn: $allowContacts)
                    if allowContacts {
                        Text("不限于已选会话。只分享已同步的普通联系人账号、昵称和微信号，不包含私密备注或 iPhone 通讯录。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("允许读取微信收藏表情", isOn: $allowSavedStickers)
                    if allowSavedStickers {
                        Text("单独授权整个收藏列表，不包括官方表情包。客户端只能读取列表；启用操作请求后，改动也须逐项确认。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("允许客户端提出操作请求", isOn: $allowRequests)
                    if allowRequests {
                        Text(allowFriendRequests
                             ? "也可提出接受好友申请的请求；须在 iPhone 上核对。"
                             : "包括发送文字、分享链接、撤回本机发送的消息及生成摘要。须在 iPhone 上核对。")
                            .font(.footnote).foregroundStyle(.secondary)
                        if !threads.isEmpty {
                            Toggle("允许提议发送普通文件", isOn: $allowFileSends)
                            if allowFileSends {
                                Text("仅限所选会话。一次暂存一个文件，最多 4 MiB；你在 iPhone 上核对后才会发送。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Toggle("允许提议发送图片", isOn: $allowImageSends)
                            if allowImageSends {
                                Text("仅限所选会话。图片最多 4 MiB，确认前只在 iPhone 上生成预览，不会上传到微信。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Toggle("允许提议发送视频", isOn: $allowVideoSends)
                            if allowVideoSends {
                                Text("仅限所选会话。视频最多 4 MiB、120 秒，你在 iPhone 上预览并确认后才会发送。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Toggle("允许提议发送语音消息", isOn: $allowVoiceSends)
                            if allowVoiceSends {
                                Text("仅限所选会话。你可在 iPhone 上试听并确认段数，不需要麦克风。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Toggle("允许提议同步已读", isOn: $allowReadUpdates)
                            if allowReadUpdates {
                                Text("只限所选会话。每次都要在 iPhone 上核对会话与截至时间；接到新消息后须重新申请。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if allowTaskStatus {
                                Toggle("允许提议取消待发送文字", isOn: $allowQueuedCancellation)
                                if allowQueuedCancellation {
                                    Text("只限所选会话中尚未提交的本机文字任务；每次都须在 iPhone 上核对并确认。")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            Toggle("允许提议更改置顶与免打扰", isOn: $allowThreadPreferences)
                            if allowThreadPreferences {
                                Text("只限所选会话。先在 iPhone 上从微信读取当前设置，再确认具体更改。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if allowGroupRosters && canShareGroupRosters {
                                Toggle("允许提议管理所选群聊", isOn: $allowGroupManagement)
                                if allowGroupManagement {
                                    Text("修改群资料、成员或退群均需在 iPhone 上核对并确认。添加成员还需授权联系人读取。")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Toggle("允许提议查找并添加好友", isOn: $allowFriendDiscovery)
                        if allowFriendDiscovery {
                            Text("查找一个微信号和向匹配账号发送申请，须分别在 iPhone 上确认。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if allowContacts {
                            Text("客户端还可提出删除联系人。你需要先核对好友状态，再单独确认删除。")
                                .font(.footnote).foregroundStyle(.secondary)
                            Toggle("允许提议更改备注与朋友权限", isOn: $allowContactSettings)
                            if allowContactSettings {
                                Text("只限已缓存的普通联系人。当前备注和权限只供你在 iPhone 上核对。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Toggle("允许提议新建群聊", isOn: $allowGroupCreation)
                            if allowGroupCreation {
                                Text("只邀请已授权的普通联系人。创建前须在 iPhone 上核对完整名单，新群不会自动授权给客户端。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        if allowSavedStickers {
                            if !threads.isEmpty {
                                Text("可提议向所选会话发送收藏表情，需在 iPhone 上预览并确认。发送权限不共享原件。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Toggle("允许提议制作和共享表情", isOn: $allowStickerBytes)
                            if allowStickerBytes {
                                Text("只有你在 iPhone 上确认的表情才可预览或导出。自制表情只共享生成的 GIF，不共享原始素材。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Toggle("允许提议下载并共享附件", isOn: $allowDownloads)
                        if allowDownloads {
                            Text("只限所选会话。每次确认一条消息的一个附件版本；每份共享副本最多 8 MiB。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if workspace.voiceAnswerConfigured {
                            Toggle("允许提议语音通话操作", isOn: $allowVoiceActions)
                            if allowVoiceActions {
                                Text("仅限所选会话，每项操作都要在 iPhone 上确认。发起群语音和邀请成员还需开启本机群成员读取。")
                                    .font(.footnote).foregroundStyle(.secondary)
                                if !workspace.callMicAllowed {
                                    Button("启用通话麦克风") { Task { await workspace.prepareCallMicrophone() } }
                                }
                            }
                        }
                    }
                    if mode == .lan {
                        TextField("这台 iPhone 的 Wi-Fi IPv4 地址", text: $ip)
                            .keyboardType(.decimalPad).autocorrectionDisabled()
                        Button(certificate == nil ? "选择服务器证书（.p12）" : "替换服务器证书") {
                            importCertificate = true
                        }
                        SecureField("证书密码", text: $password).autocorrectionDisabled()
                    }
                } footer: {
                    Text(mode == .loopback
                         ? "只监听 127.0.0.1。iPhone 上切换 App 会结束授权；不能用电脑的 localhost 连接这里。"
                         : "只在指定的 Wi-Fi 私有地址监听。证书须匹配该 IP，客户端须信任它。仅在可信局域网内使用，不要转发端口。")
                }
                .disabled(running)
                Section("账号归档") {
                    Toggle("允许读取本机账号归档", isOn: $allowArchive)
                    if allowArchive {
                        Text("包括此 iPhone 目前保留的会话，不限于上方所选会话。不回填旧消息，不标记已读，也不会扩大可发送消息的范围。")
                            .font(.footnote).foregroundStyle(.secondary)
                        DisclosureGroup("归档的额外权限") {
                            Toggle("允许读取归档链接地址", isOn: $allowArchiveLinks)
                            Toggle("允许读取小型归档缓存附件", isOn: $allowArchiveCached)
                            if allowRequests {
                                Toggle("允许提议下载归档附件", isOn: $allowArchiveDownloads)
                                Text("每次只处理一个版本，仍须在 iPhone 上确认。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .disabled(running)
                Section {
                    if running {
                        if let endpoint = server.endpoint {
                            Text(verbatim: endpoint).font(.footnote.monospaced()).textSelection(.enabled)
                            if let expiry = server.expiresAt {
                                LabeledContent("自动关闭", value: expiry.formatted(date: .omitted, time: .shortened))
                            }
                            Button { copyConfig(endpoint) } label: { Label("复制客户端配置", systemImage: "doc.on.doc") }
                            if let token = server.token, mode == .lan {
                                DisclosureGroup("查看临时令牌") {
                                    Text(verbatim: token).font(.caption.monospaced()).textSelection(.enabled)
                                    Text("在局域网客户端配置 Authorization: Bearer。令牌不会通过 iCloud 剪贴板分享。")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } else { ProgressView("正在启动…") }
                        Button("立即关闭接入", role: .destructive) { server.stop() }
                    } else {
                        Button("授权并开启接入") {
                            confirmedArchiveThreads = allowArchive ? Set(store.localArchiveThreads().map(\.id)) : nil
                            confirmed = true
                        }
                            .disabled((threads.isEmpty && !allowArchive) || (mode == .lan &&
                                (!LocalMCPHTTP.privateIPv4(ip) || certificate == nil || password.isEmpty)))
                    }
                } footer: {
                    Text("客户端可读取已选会话的本机预览和相关摘要。不会自动执行微信操作。离开此页、切换账号、锁屏或满 10 分钟后关闭。")
                }
                if running, let queue = server.approvalQueue {
                    LocalMCPReviewSection(queue: queue, grantedThreads: threads, archiveThreads: activeArchiveThreads,
                                          store: store, workspace: workspace,
                                          summaries: summaries, savedStickers: savedStickers, downloads: downloads,
                                          fileUploads: fileUploads)
                }
                if running, let shelf = savedStickers {
                    Section("收藏表情") {
                        if let count = shelf.snapshot?.order.count {
                            LabeledContent("本次共享", value: "\(count) 项")
                        }
                        if shelf.loading { ProgressView("正在读取微信收藏…") }
                        else {
                            Button("从微信刷新收藏") { Task { await loadStickers(shelf) } }
                                .disabled(server.approvalQueue?.current?.phase == .working)
                        }
                    }
                }
                if let notice { Text(verbatim: notice).foregroundStyle(.secondary) }
                if server.status == .failed {
                    Text("接入未启动，请检查 Wi-Fi 地址、局域网访问权限与证书。").foregroundStyle(.secondary)
                }
            } else {
                ContentUnavailableView("接入不可用", systemImage: "lock", description: Text("解锁并连接当前微信账号后再试。"))
            }
        }
        .navigationTitle("MCP 接入")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: ready) { if !ready { server.stop(); confirmed = false } }
        .onChange(of: allowRequests) {
            if !allowRequests {
                allowFriendDiscovery = false; allowVoiceActions = false; allowStickerBytes = false; allowDownloads = false
                allowFileSends = false
                allowImageSends = false
                allowVideoSends = false
                allowVoiceSends = false
                allowArchiveDownloads = false
                allowQueuedCancellation = false
            }
        }
        .onChange(of: allowArchive) {
            if !allowArchive { allowArchiveLinks = false; allowArchiveCached = false; allowArchiveDownloads = false }
        }
        .onChange(of: running) { if !running { activeArchiveThreads.removeAll() } }
        .onChange(of: allowSavedStickers) { if !allowSavedStickers { allowStickerBytes = false } }
        .onChange(of: allowTaskStatus) { if !allowTaskStatus { allowQueuedCancellation = false } }
        .onChange(of: canShareGroupRosters) { if !canShareGroupRosters { allowGroupRosters = false } }
        .onChange(of: workspace.shortcutDraftScope(store: store)) { _, _ in server.stop(); confirmed = false }
        .onDisappear { server.stop(); clearCertificate() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            server.stop()
            clearCertificate()
        }
        .fileImporter(isPresented: $importCertificate, allowedContentTypes: [.pkcs12]) { result in
            guard case .success(let url) = result else { return }
            loadCertificate(url)
        }
        .alert("允许本次 MCP 接入？", isPresented: $confirmed) {
            Button("开启接入") { start() }
            Button("取消", role: .cancel) { confirmedArchiveThreads = nil }
        } message: {
            Text(consentSummary)
        }
    }

    private var consentSummary: String {
        var details = ["所选会话：\(threads.count) 个。持有临时令牌的客户端可读取这些会话的预览。"]
        if let archive = confirmedArchiveThreads {
            details.append("账号归档：可读取当前 \(archive.count) 个本机会话，不扩大普通操作范围。")
            if allowArchiveLinks { details.append("允许读取归档链接地址。") }
            if allowArchiveCached { details.append("允许读取小型归档缓存附件。") }
            if allowRequests && allowArchiveDownloads { details.append("归档下载须在 iPhone 上另行确认。") }
        }
        if allowGroupRosters && canShareGroupRosters { details.append("可读取所选群聊的本机成员。") }
        if allowCachedMedia { details.append("可读取所选会话的小型缓存附件。") }
        if allowSyncEvents && !threads.isEmpty { details.append("可回放所选会话的本机同步事件。") }
        if allowTaskStatus && !threads.isEmpty { details.append("可读取所选会话的发送和下载任务状态。") }
        if allowTaskStatus && allowRequests && allowQueuedCancellation && !threads.isEmpty {
            details.append("可提议取消所选会话中尚未提交的本机文字发送。")
        }
        if allowRequests && allowReadUpdates && !threads.isEmpty { details.append("可提议同步所选会话的已读状态。") }
        if allowRequests && allowThreadPreferences && !threads.isEmpty {
            details.append("可提议更改所选会话的置顶与免打扰。")
        }
        if allowRequests && allowGroupManagement && allowGroupRosters && canShareGroupRosters {
            details.append("可提议管理所选群聊，需核对群资料并确认。")
        }
        if allowWebLinks { details.append("可读取所选会话链接卡片的完整地址。") }
        if allowFriendRequests { details.append("可读取本机好友申请。") }
        if allowContacts { details.append("可读取本机普通联系人，不包括私密备注。") }
        if allowContacts && allowRequests { details.append("删除联系人须先核对好友状态，再由你确认。") }
        if allowContacts && allowRequests && allowContactSettings { details.append("可提议更改备注与朋友权限，现有设置不会分享。") }
        if allowContacts && allowRequests && allowGroupCreation { details.append("可提议新建群聊，新群不会自动获得接入授权。") }
        if allowSavedStickers { details.append("可读取微信收藏表情列表。") }
        if allowSavedStickers && allowRequests && !threads.isEmpty {
            details.append("可提议向所选会话发送收藏表情。")
        }
        if allowSavedStickers && allowRequests && allowStickerBytes { details.append("确认后可共享指定的表情。") }
        if allowRequests && allowDownloads { details.append("确认后可下载所选会话的附件。") }
        if allowRequests && allowFileSends && !threads.isEmpty { details.append("可暂存并提议发送普通文件，每件不超过 4 MiB。") }
        if allowRequests && allowImageSends && !threads.isEmpty { details.append("可暂存并提议发送图片，每张不超过 4 MiB。") }
        if allowRequests && allowVideoSends && !threads.isEmpty { details.append("可暂存并提议发送视频，每段不超过 4 MiB。") }
        if allowRequests && allowVoiceSends && !threads.isEmpty { details.append("可暂存并提议发送语音消息，需在本机试听和确认。") }
        if allowRequests && allowVoiceActions { details.append("可提议语音操作，不共享音频。") }
        if allowRequests && allowFriendDiscovery { details.append("查找和发送好友申请须分别确认。") }
        details.append(allowRequests ? "操作请求须在 iPhone 上确认。" : "本次授权为只读。")
        return details.joined(separator: "\n")
    }

    private func start() {
        defer { confirmedArchiveThreads = nil }
        let archiveScope = allowArchive ? confirmedArchiveThreads : nil
        guard ready, !allowArchive || archiveScope != nil,
              let lease = workspace.shortcutDraftScope(store: store) else { return }
        let route: LocalMCPListener.Mode
        if mode == .lan {
            guard let certificate, LocalMCPHTTP.privateIPv4(ip),
                  let identity = Self.identity(certificate, password: password) else {
                notice = "无法读取 TLS 身份；请核对证书和密码。"; return
            }
            route = .lan(address: ip, identity: identity)
            clearCertificate()
        } else { route = .loopback }
        let allowed = { [weak workspace = workspace, weak store = store] in
            guard let workspace, let store else { return false }
            return UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable &&
                workspace.shortcutDraftScope(store: store) == lease
        }
        let requests = allowRequests ? LocalMCPRequests(permitted: allowed) : nil
        let archivedDownloads = archiveScope != nil && allowArchiveDownloads
        let transferGrant = allowRequests && (allowDownloads || archivedDownloads) ?
            LocalMCPAttachmentDownloads(permitted: allowed) : nil
        let uploadGrant = allowRequests && (allowFileSends || allowImageSends || allowVideoSends || allowVoiceSends) && !threads.isEmpty ?
            LocalMCPFileUploads(permitted: allowed) : nil
        let friendReceipt: ((String) throws -> FriendRequestJournal.Record?)?
        if allowRequests && allowFriendDiscovery {
            friendReceipt = { [weak workspace = workspace, weak store = store] operation in
                guard let workspace, let store, allowed() else { throw FriendIssue.unavailable }
                return try workspace.reviewedFriendSendReceipt(operation: operation, in: store)
            }
        } else { friendReceipt = nil }
        let voiceState: ((String) -> LocalMCPVoiceState?)?
        if allowRequests && allowVoiceActions && workspace.voiceAnswerConfigured {
            voiceState = { [weak workspace = workspace, weak store = store] thread in
                guard let workspace, let store, allowed() else { return nil }
                return workspace.mcpVoiceState(thread: thread, store: store)
            }
        } else { voiceState = nil }
        let shelf = allowSavedStickers ? LocalMCPSavedStickers(allowBytes: allowRequests && allowStickerBytes,
                                                               permitted: allowed) : nil
        let stickerReceipt: ((String) throws -> StickerLibraryJournal.Reviewed?)?
        if allowRequests && shelf != nil {
            stickerReceipt = { [weak workspace = workspace, weak store = store] operation in
                guard let workspace, let store, allowed() else { throw StickerIssue.unsupported }
                return try workspace.reviewedStickerReceipt(operation, store: store)
            }
        } else { stickerReceipt = nil }
        let readCache: ((ChatMessage, LocalMediaStatus.Variant) -> LocalMCPMediaCopy.Lookup)?
        if allowCachedMedia || (archiveScope != nil && allowArchiveCached) {
            readCache = { [weak workspace = workspace, weak store = store] row, variant in
                guard let workspace, let store else { return .missing }
                return workspace.mcpCachedMedia(row, variant: variant, in: store)
            }
        } else {
            readCache = nil
        }
        guard let service = LocalMCPService(store: store, threads: threads, summaries: summaries, requests: requests,
                                            includeGroupRosters: allowGroupRosters && canShareGroupRosters,
                                            includeFriendRequests: allowFriendRequests,
                                            includeContacts: allowContacts,
                                            includeWebLinks: allowWebLinks,
                                            includeSyncEvents: allowSyncEvents,
                                            includeTasks: allowTaskStatus,
                                            downloadTasks: allowTaskStatus ? { [weak workspace = workspace, weak store = store] in
                                                guard let workspace, let store, allowed() else { return [] }
                                                return workspace.localDownloadTasks(for: store)
                                            } : nil,
                                            allowQueuedCancellation: allowRequests && allowTaskStatus && allowQueuedCancellation,
                                            includeReadUpdates: allowRequests && allowReadUpdates,
                                            includeThreadPreferences: allowRequests && allowThreadPreferences,
                                            includeContactSettings: allowRequests && allowContactSettings,
                                            includeGroupManagement: allowRequests && allowGroupManagement,
                                            includeGroupCreation: allowRequests && allowGroupCreation,
                                            observeMedia: { [weak workspace = workspace, weak store = store] row in
                                                guard let workspace, let store else { return .init() }
                                                return workspace.localMediaObservation(row, inbox: store)
                                            }, cachedMedia: allowCachedMedia ? readCache : nil, friendSendReceipt: friendReceipt,
                                            voiceState: voiceState,
                                            savedStickers: shelf, stickerReceipt: stickerReceipt,
                                            downloads: transferGrant,
                                            fileUploads: uploadGrant,
                                            allowFileUploads: allowFileSends, allowImageUploads: allowImageSends,
                                            allowVideoUploads: allowVideoSends,
                                            allowVoiceUploads: allowVoiceSends,
                                            selectedDownloadsEnabled: allowDownloads,
                                            archiveDownloadsEnabled: archivedDownloads,
                                            archiveThreads: archiveScope, includeArchivedWebLinks: allowArchiveLinks,
                                            cachedArchiveMedia: allowArchiveCached && archiveScope != nil ? readCache : nil,
                                            permitted: allowed) else {
            notice = "有会话不再可读，请重新选择。"; return
        }
        notice = nil
        do {
            try server.start(mode: route, service: service, permitted: allowed)
            savedStickers = shelf
            downloads = transferGrant
            fileUploads = uploadGrant
            activeArchiveThreads = archiveScope ?? []
            if let shelf { Task { await loadStickers(shelf) } }
        }
        catch { notice = "无法启动，请检查当前账号和指定的网络地址。" }
    }

    private func loadStickers(_ shelf: LocalMCPSavedStickers) async {
        guard running, savedStickers === shelf, server.approvalQueue?.current?.phase != .working,
              shelf.beginLoad() else { return }
        defer { shelf.endLoad() }
        do {
            let result = try await workspace.stickerLibrary(["command": "saved"], permitted: { shelf.isAuthorized })
            guard savedStickers === shelf, shelf.isAuthorized else { return }
            shelf.install(result)
            notice = nil
        } catch {
            if savedStickers === shelf, shelf.isAuthorized { notice = "未能刷新微信收藏，请稍后重试。" }
        }
    }

    private func loadCertificate(_ url: URL) {
        clearCertificate()
        do {
            certificate = try Self.readCertificate(url)
            notice = nil
        } catch { notice = "请选择不超过 128 KB 的有效 .p12 证书。" }
    }

    static func readCertificate(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let resource = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resource.isRegularFile == true, let size = resource.fileSize, (1...131_072).contains(size)
        else { throw LocalMCPListener.Issue.configuration }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 131_073), data.count == size
        else { throw LocalMCPListener.Issue.configuration }
        return data
    }

    static func identity(_ data: Data, password: String) -> SecIdentity? {
        guard (1...256).contains(password.utf8.count) else { return nil }
        let options = [kSecImportExportPassphrase as String: password]
        var output: CFArray?
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &output) == errSecSuccess,
              let items = output as? [[String: Any]], items.count == 1,
              let item = items[0][kSecImportItemIdentity as String],
              CFGetTypeID(item as CFTypeRef) == SecIdentityGetTypeID() else { return nil }
        return (item as! SecIdentity)
    }

    private func clearCertificate() { certificate = nil; password = "" }

    private func copyConfig(_ endpoint: String) {
        guard ready, server.endpoint == endpoint, let token = server.token, let expiry = server.expiresAt else { return }
        let configuration = ["url": endpoint, "headers": ["Authorization": "Bearer \(token)"]] as [String: Any]
        guard let data = try? JSONSerialization.data(withJSONObject: configuration, options: [.prettyPrinted, .sortedKeys]) else { return }
        UIPasteboard.general.setItems([["public.utf8-plain-text": String(decoding: data, as: UTF8.self)]],
                                      options: [.localOnly: true, .expirationDate: expiry])
        notice = "已复制临时配置；剪贴板不会跨设备同步。"
    }
}
#endif
