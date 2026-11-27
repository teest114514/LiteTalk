import CoreFoundation
import Foundation
import Observation

/// This login-only endpoint can exist without opening the account inbox.
/// Neither client input nor a login read calls the native session directly.
@MainActor
@Observable
final class LocalMCPLogin: LocalMCPResponder {
    enum Stage: String {
        case idle, starting, awaitingScan = "awaiting_scan", awaitingApproval = "awaiting_approval"
        case approved, finishing, connected, disconnecting, loggingOut = "logging_out", failed

        var signingIn: Bool {
            switch self {
            case .starting, .awaitingScan, .awaitingApproval, .approved, .finishing: true
            default: false
            }
        }
    }

    enum Action: Equatable {
        case start(force: Bool), disconnect, logout, forget

        var name: String {
            switch self {
            case .start: "start"
            case .disconnect: "disconnect"
            case .logout: "logout"
            case .forget: "forget"
            }
        }

        var title: String {
            switch self {
            case .start(let force): force ? "请求新的扫码授权" : "开始或恢复授权连接"
            case .disconnect: "断开本机会话"
            case .logout: "退出此账号的微信登录"
            case .forget: "删除本机授权记录"
            }
        }
    }

    struct Snapshot {
        let lease: UUID
        let stage: Stage
        var saved = false
        var canDisconnect = false
        var canLogout = false
        var canForget = false
        var canStart = false

        func allows(_ action: Action) -> Bool {
            switch action {
            case .start: canStart
            case .disconnect: canDisconnect
            case .logout: canLogout
            case .forget: canForget
            }
        }
    }

    enum Outcome: String {
        case started, disconnected, credentialsCleared = "credentials_cleared"
        case logoutConfirmed = "logout_confirmed", logoutRejected = "logout_rejected"
        case logoutNotSubmitted = "logout_not_submitted", uncertain
        case notApplied = "not_applied", declined, expired
    }

    enum Review: Equatable {
        case awaiting, working, done(Outcome)
        var code: String {
            switch self {
            case .awaiting: "awaiting_confirmation"
            case .working: "processing"
            case .done(let result): result.rawValue
            }
        }
    }

    struct Entry: Identifiable, Equatable {
        let id: UUID
        let action: Action
        let lease: UUID
        let deadline: ContinuousClock.Instant
        var review: Review = .awaiting
    }

    struct QR {
        let challenge: UUID
        let png: Data
    }

    private let permitted: () -> Bool
    private let snapshot: () -> Snapshot
    private let qr: () -> QR?
    private var entries: [UUID: Entry] = [:]
    private(set) var currentID: UUID?
    private(set) var lastOutcome: Outcome?
    private var lastStart: UUID?
    private var revoked = false
    private var sharedQR: (challenge: UUID, until: ContinuousClock.Instant)?

    init(permitted: @escaping () -> Bool, snapshot: @escaping () -> Snapshot, qr: @escaping () -> QR? = { nil }) {
        self.permitted = permitted
        self.snapshot = snapshot
        self.qr = qr
    }

    var requests: LocalMCPRequests? { nil }
    var isAuthorized: Bool { !revoked && permitted() }
    var current: Entry? { currentID.flatMap { entries[$0] } }

    func stop() {
        revoked = true
        currentID = nil
        entries.removeAll()
        sharedQR = nil
        lastStart = nil
    }

    func begin(_ id: UUID, now: ContinuousClock.Instant = .now) -> Entry? {
        expire(now: now)
        let native = snapshot()
        guard isAuthorized, let entry = current, entry.id == id, entry.review == .awaiting,
              native.lease == entry.lease, native.allows(entry.action)
        else { return nil }
        entries[id]?.review = .working
        return entries[id]
    }

    func owns(_ entry: Entry) -> Bool {
        isAuthorized && currentID == entry.id && entries[entry.id]?.review == .working
    }

    func finish(_ id: UUID, as outcome: Outcome) {
        guard isAuthorized, currentID == id, entries[id]?.review == .working else { return }
        complete(id, as: outcome)
    }

    func decline(_ id: UUID) {
        guard isAuthorized, currentID == id, entries[id]?.review == .awaiting else { return }
        complete(id, as: .declined)
    }

    func expire(now: ContinuousClock.Instant = .now) {
        guard isAuthorized, let entry = current, entry.review == .awaiting else { return }
        if snapshot().lease != entry.lease { complete(entry.id, as: .notApplied) }
        else if entry.deadline <= now { complete(entry.id, as: .expired) }
    }

    private func complete(_ id: UUID, as outcome: Outcome) {
        entries[id]?.review = .done(outcome)
        currentID = nil
        lastOutcome = outcome
    }

    func shareQR(_ challenge: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        guard isAuthorized, snapshot().stage == .awaitingScan, validQR()?.challenge == challenge else { return false }
        sharedQR = (challenge, now + .seconds(30))
        return true
    }

    func concealQR() { sharedQR = nil }

    private func validQR() -> QR? {
        guard let image = qr(), (8...192 * 1024).contains(image.png.count),
              image.png.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        else { return nil }
        return image
    }

    private func stage(_ action: Action, native: Snapshot, now: ContinuousClock.Instant) -> Entry? {
        if let entry = current {
            return entry.lease == native.lease && entry.action == action ? entry : nil
        }
        guard native.allows(action), entries.count < 24 else { return nil }
        let entry = Entry(id: UUID(), action: action, lease: native.lease, deadline: now + .seconds(120))
        entries[entry.id] = entry
        currentID = entry.id
        lastOutcome = nil
        if case .start = action { lastStart = entry.id; concealQR() }
        return entry
    }

    func respond(to body: Data) -> (status: Int, body: Data) {
        guard isAuthorized else { return (403, Data()) }
        guard let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String,
              Set(request.keys).isSubset(of: ["jsonrpc", "method", "params", "id"]),
              request["params"] == nil || request["params"] is [String: Any]
        else { return fail(id: NSNull(), code: -32600, status: 400) }
        guard let id = request["id"] else {
            return (["notifications/initialized", "notifications/cancelled"].contains(method) ? 202 : 400, Data())
        }
        let validID = (id as? String).map { $0.utf8.count <= 128 } ?? Self.validInteger(id, in: -9_007_199_254_740_991...9_007_199_254_740_991)
        guard validID else { return fail(id: NSNull(), code: -32600, status: 400) }
        let params = request["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            guard let version = params["protocolVersion"] as? String, (1...64).contains(version.utf8.count)
            else { return fail(id: id, code: -32602) }
            result = ["protocolVersion": LocalMCPHTTP.protocolVersion, "capabilities": ["tools": ["listChanged": false]],
                      "serverInfo": ["name": "xiaomei-login", "version": "1.0"]]
        case "ping": result = [:]
        case "tools/list": result = ["tools": [Self.tool]]
        case "tools/call":
            guard params["name"] as? String == "wechat_login",
                  params["arguments"] == nil || params["arguments"] is [String: Any],
                  let reply = call(params["arguments"] as? [String: Any] ?? [:])
            else {
                return encoded(["jsonrpc": "2.0", "id": id, "result": [
                    "isError": true, "content": [["type": "text", "text": "Login action unavailable or outside this grant."]]
                ]])
            }
            guard isAuthorized else { return (403, Data()) }
            result = reply
        default: return fail(id: id, code: -32601)
        }
        return encoded(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static let tool: [String: Any] = [
        "name": "wechat_login",
        "description": "Manage the single iPhone account selected by the owner. Mutations require confirmation on the iPhone. Wait reads current state immediately; poll the same operationId. A QR is included only after the owner shares that exact challenge.",
        "inputSchema": ["type": "object", "required": ["action"], "additionalProperties": false,
            "properties": [
                "action": ["type": "string", "enum": ["status", "start", "wait", "disconnect", "logout", "forget"]],
                "accountId": ["type": "string", "enum": ["iphone"]],
                "force": ["type": "boolean"],
                "confirm": ["type": "boolean"],
                "operationId": ["type": "string", "maxLength": 36],
                "timeoutMs": ["type": "integer", "minimum": 1000, "maximum": 300000]
            ] as [String: Any]]
    ]

    private func call(_ args: [String: Any]) -> [String: Any]? {
        guard isAuthorized, let name = args["action"] as? String, args["accountId"] == nil || args["accountId"] as? String == "iphone"
        else { return nil }
        let allowed: Set<String>
        switch name {
        case "status": allowed = ["operationId"]
        case "wait": allowed = ["timeoutMs", "operationId"]
        case "start": allowed = ["timeoutMs", "force"]
        case "disconnect", "logout": allowed = []
        case "forget": allowed = ["confirm"]
        default: return nil
        }
        guard Set(args.keys).isSubset(of: allowed.union(["action", "accountId"])),
              args["timeoutMs"].map({ Self.validInteger($0, in: 1000...300000) }) ?? true else { return nil }
        func flag(_ name: String, absent: Bool = false) -> Bool? {
            guard let raw = args[name] else { return absent }
            guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            return value.boolValue
        }
        let now = ContinuousClock.now
        expire(now: now)
        let native = snapshot()
        var entry: Entry?
        if let raw = args["operationId"] {
            guard let value = raw as? String, value.utf8.count == 36, let id = UUID(uuidString: value),
                  let found = entries[id] else { return nil }
            entry = found
        }
        switch name {
        case "status": break
        case "wait":
            if entry == nil {
                entry = lastStart.flatMap { entries[$0] }.flatMap { $0.lease == native.lease ? $0 : nil }
            }
        case "start":
            guard let force = flag("force") else { return nil }
            if native.stage.signingIn {
                entry = lastStart.flatMap { entries[$0] }.flatMap { $0.lease == native.lease ? $0 : nil }
            } else if native.stage == .connected {
                guard !force else { return nil }
            } else {
                guard let planned = stage(.start(force: force), native: native, now: now) else { return nil }
                entry = planned
            }
        case "disconnect", "logout", "forget":
            if name == "forget", flag("confirm") != true { return nil }
            let action: Action = name == "logout" ? .logout : (name == "forget" ? .forget : .disconnect)
            guard let planned = stage(action, native: native, now: now) else { return nil }
            entry = planned
        default: return nil
        }
        var state: [String: Any] = ["accountId": "iphone", "connected": native.stage == .connected,
                                   "state": native.stage.rawValue, "savedOnDevice": native.saved]
        if let entry {
            state["operationId"] = entry.id.uuidString
            state["action"] = entry.action.name
            state["requestStatus"] = entry.review.code
        }
        var image: [String: Any]?
        if name == "wait" || name == "start" {
            state["pollAfterMs"] = 1200
            let loginEntry = entry.map { $0.action.name == "start" && $0.lease == native.lease } ?? true
            if loginEntry, native.stage == .awaitingScan, let qr = validQR() {
                let approved = sharedQR?.challenge == qr.challenge && (sharedQR?.until ?? now) > now
                state["qrShared"] = approved
                if approved {
                    image = ["type": "image", "mimeType": "image/png", "data": qr.png.base64EncodedString()]
                }
            }
        }
        guard isAuthorized, let text = try? JSONSerialization.data(withJSONObject: state) else { return nil }
        var content: [[String: Any]] = [["type": "text", "text": String(decoding: text, as: UTF8.self)]]
        if let image { content.append(image) }
        return ["content": content]
    }

    private static func validInteger(_ raw: Any, in bounds: ClosedRange<Double>) -> Bool {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return bounds.contains(number.doubleValue) && number.doubleValue.rounded(.towardZero) == number.doubleValue
    }

    private func fail(id: Any, code: Int, status: Int = 200) -> (Int, Data) {
        (status, encoded(["jsonrpc": "2.0", "id": id,
            "error": ["code": code, "message": "Invalid login request"]]).1)
    }

    private func encoded(_ value: [String: Any]) -> (Int, Data) {
        (200, (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])) ?? Data())
    }
}

#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct LocalMCPLoginControls: View {
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var listener = LocalMCPListener()
    @State private var service: LocalMCPLogin?
    @State private var usesLAN = false
    @State private var address = ""
    @State private var certificate: Data?
    @State private var password = ""
    @State private var importing = false
    @State private var confirmStart = false
    @State private var confirmShare = false
    @State private var shareChallenge: UUID?
    @State private var notice: String?

    private var ready: Bool {
        scene == .active && UIApplication.shared.isProtectedDataAvailable && workspace.mcpLoginAvailable
    }

    var body: some View {
        Section {
            if let endpoint = listener.endpoint, let token = listener.token, let deadline = listener.expiresAt {
                LabeledContent("接入有效至") { Text(deadline, style: .time) }
                ShareEndpointCopy(endpoint: endpoint, token: token, deadline: deadline)
                if let service {
                    if let entry = service.current {
                        Label(entry.action.title, systemImage: "person.badge.shield.checkmark").font(.headline)
                        switch entry.review {
                        case .awaiting:
                            Text(explanation(entry.action)).font(.footnote).foregroundStyle(.secondary)
                            Button("确认此请求", role: destructive(entry.action) ? .destructive : nil) {
                                approve(entry, on: service)
                            }
                            .disabled(!ready || !workspace.mcpLoginSnapshot().allows(entry.action))
                            Button("拒绝请求", role: .cancel) { service.decline(entry.id) }
                        case .working:
                            ProgressView("正在处理…")
                        case .done: EmptyView()
                        }
                    }
                    if let currentQR = workspace.mcpLoginQRCode() {
                        Button {
                            shareChallenge = currentQR.challenge
                            confirmShare = true
                        } label: {
                            Label("向此客户端共享扫码图 30 秒", systemImage: "qrcode")
                        }
                        Button("停止共享扫码图") { service.concealQR(); notice = nil }
                    }
                    if let outcome = service.lastOutcome {
                        Text(outcome.label).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button("关闭登录接入", role: .destructive) { endGrant() }
            } else if listener.status == .starting {
                ProgressView("正在开启登录接入…")
                Button("取消", role: .cancel) { endGrant() }
            } else {
                DisclosureGroup {
                    Picker("接入范围", selection: $usesLAN) {
                        Text("仅本机").tag(false)
                        Text("受信 Wi-Fi（HTTPS）").tag(true)
                    }
                    if usesLAN {
                        TextField("iPhone 的 Wi-Fi IPv4 地址", text: $address)
                            .textContentType(nil).keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                        Button(certificate == nil ? "导入 TLS 证书（.p12）" : "更换 TLS 证书（.p12）") { importing = true }
                        SecureField("证书密码", text: $password).autocorrectionDisabled()
                    }
                    Button {
                        confirmStart = true
                    } label: {
                        Label("开启临时登录接入", systemImage: "key.horizontal")
                    }
                    .disabled(!ready || (usesLAN &&
                        (!LocalMCPHTTP.privateIPv4(address) || certificate == nil || password.isEmpty)))
                } label: {
                    Label("配置登录接入", systemImage: "switch.2")
                }
                if listener.status == .failed {
                    Text("接入未启动。使用 Wi-Fi 时，请检查地址、证书和局域网权限。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("MCP 登录管理")
        } footer: {
            Text("不读取聊天。登录、断开、退出或删除本机授权，均须在这台 iPhone 上确认。")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pkcs12]) { result in
            guard case .success(let url) = result else { return }
            certificate = nil
            do { certificate = try LocalMCPPanel.readCertificate(url); notice = nil }
            catch { notice = "请选择不超过 128 KB 的有效 .p12 证书。" }
        }
        .confirmationDialog("开启临时登录接入？", isPresented: $confirmStart, titleVisibility: .visible) {
            Button("开启 10 分钟") { startGrant() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅向可信客户端提供地址和令牌。离开本页、锁屏或 App 进入后台即关闭。二维码不会自动共享。")
        }
        .confirmationDialog("共享本次扫码图？", isPresented: $confirmShare, titleVisibility: .visible) {
            Button("共享 30 秒") {
                defer { shareChallenge = nil }
                guard let shareChallenge,
                      service?.shareQR(shareChallenge) == true else { notice = "此二维码已不可共享。"; return }
                notice = "扫码图已授权共享，扫码登录仍须在手机上确认。"
            }
            Button("取消", role: .cancel) { shareChallenge = nil }
        } message: {
            Text("只有持有本次令牌的客户端可以读取此二维码。仅向你信任的设备共享。")
        }
        .task(id: service?.currentID) {
            guard let service, let entry = service.current else { return }
            do { try await ContinuousClock().sleep(until: entry.deadline) } catch { return }
            service.expire()
        }
        .onChange(of: workspace.phase) { service?.expire() }
        .onChange(of: scene) { if scene != .active { endGrant() } }
        .onChange(of: listener.status) {
            if listener.status == .stopped || listener.status == .failed { clearGrant() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            endGrant()
        }
        .onDisappear { endGrant() }
    }

    private func explanation(_ action: LocalMCPLogin.Action) -> String {
        switch action {
        case .start(let force): force ? "请求新的扫码图，不使用本机已保存的授权。" : "优先恢复已保存的授权，否则请求扫码图。"
        case .disconnect: "结束本机会话，不删除保存的授权或聊天。"
        case .logout: "结束本机会话并向微信提交一次退出，不影响历史记录；其他设备状态未知。"
        case .forget: "仅删除本机的恢复授权。下次需扫码，保留当前会话和聊天记录。"
        }
    }

    private func destructive(_ action: LocalMCPLogin.Action) -> Bool {
        action == .logout || action == .forget
    }

    private func approve(_ request: LocalMCPLogin.Entry, on service: LocalMCPLogin) {
        guard ready, let entry = service.begin(request.id) else { return }
        Task {
            let outcome = await workspace.applyMCPLogin(entry, permitted: { service.owns(entry) })
            service.finish(entry.id, as: outcome)
        }
    }

    private func startGrant() {
        guard ready else { return }
        notice = nil
        let mode: LocalMCPListener.Mode
        if usesLAN {
            guard let certificate, LocalMCPHTTP.privateIPv4(address),
                  let identity = LocalMCPPanel.identity(certificate, password: password) else {
                password = ""
                notice = "无法读取 TLS 证书，请核对证书和密码。"; return
            }
            mode = .lan(address: address, identity: identity)
            self.certificate = nil
            password = ""
        } else { mode = .loopback }
        let allowed = { [weak workspace = workspace] in
            UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable &&
                workspace?.mcpLoginAvailable == true
        }
        let fallback = LocalMCPLogin.Snapshot(lease: UUID(), stage: .idle)
        let grant = LocalMCPLogin(permitted: allowed, snapshot: { [weak workspace = workspace] in
            workspace?.mcpLoginSnapshot() ?? fallback
        }, qr: { [weak workspace = workspace] in workspace?.mcpLoginQRCode() })
        do {
            try listener.start(mode: mode, service: grant, permitted: allowed)
            service = grant
        } catch {
            notice = "无法开启登录接入。请核对当前网络和授权状态。"
        }
    }

    private func clearGrant() {
        service = nil
        shareChallenge = nil
        confirmShare = false
        notice = nil
    }

    private func endGrant() {
        listener.stop()
        clearGrant()
        certificate = nil
        password = ""
        confirmStart = false
    }
}

private struct ShareEndpointCopy: View {
    let endpoint: String
    let token: String
    let deadline: Date
    @State private var copied = false
    var body: some View {
        Button {
            UIPasteboard.general.setItems([["public.utf8-plain-text": endpoint + "\nAuthorization: Bearer " + token]],
                                          options: [.localOnly: true, .expirationDate: deadline])
            copied = true
        } label: {
            Label(copied ? "已复制，可再次复制" : "复制连接地址和令牌", systemImage: "doc.on.doc")
        }
        .onChange(of: token) { copied = false }
    }
}

private extension LocalMCPLogin.Outcome {
    var label: String {
        switch self {
        case .started: "登录流程已开启，请查看上方连接状态。"
        case .disconnected: "已开始断开本机会话。"
        case .credentialsCleared: "已删除本机恢复授权。"
        case .logoutConfirmed: "微信已确认退出。"
        case .logoutRejected: "微信未接受退出请求；本机会话已结束。"
        case .logoutNotSubmitted: "未向微信提交退出，请查看上方状态。"
        case .uncertain: "结果尚未确认，请查看上方连接状态。"
        case .notApplied: "未执行：当前会话或连接状态已变化。"
        case .declined: "你已拒绝此请求。"
        case .expired: "此请求已过期。"
        }
    }
}
#endif
