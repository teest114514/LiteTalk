import Security
import SwiftUI

enum PaymentRPCError: Error {
    case signingKeyNotConfigured
    case serviceError(String)
}

enum WCPaySignKeyStore {
    static let defaultKey = "3ECA2F6FFA6D4952ABBACA5A7B067D23"
    private static let service = "dev.agentwechat.xiaomei.wcpaysign"
    private static let account = "default"

    static func readOrInitialize() -> String {
        if let existing = read() {
            return existing
        }
        _ = save(defaultKey)
        return defaultKey
    }

    static func read() -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.count == 32 else { return nil }
        return value
    }

    static func save(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        delete()
        guard !trimmed.isEmpty else { return true }
        guard trimmed.count == 32,
              trimmed.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              let data = trimmed.data(using: .utf8) else { return false }
        let attrs: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData: data,
        ]
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

struct PaymentSelection: Identifiable {
    var id: MessageKey { message.key }
    let message: ChatMessage
    let card: PaymentCardProjection
}

struct PaymentCardBubbleView: View {
    let message: ChatMessage
    let card: PaymentCardProjection
    let state: PaymentUpdate?

    private var effectiveTransferStatus: UInt8 {
        if let state, state.kind == .transfer { return state.status }
        let initial = card.initialStatus ?? 1
        if [0, 1, 7].contains(initial), let invalid = card.invalidTime, invalid > 0,
           Date().timeIntervalSince1970 > Double(invalid) {
            return 2
        }
        return initial
    }

    private var isSettledOrExpired: Bool {
        switch card.kind {
        case "transfer":
            return [2, 3, 4, 5].contains(effectiveTransferStatus)
        case "redPacket":
            return state?.label(outgoing: message.outgoing) != nil
        default:
            return false
        }
    }

    private var accentColor: Color {
        let base = Color(red: 0.98, green: 0.616, blue: 0.231)
        return isSettledOrExpired ? base.opacity(0.55) : base
    }

    @ViewBuilder
    private var cardIcon: some View {
        switch card.kind {
        case "redPacket":
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(red: 0.898, green: 0.302, blue: 0.259))
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(Color.black.opacity(0.08))
                        .frame(height: 12)
                    Spacer()
                }
                Circle()
                    .fill(Color(red: 0.96, green: 0.80, blue: 0.44))
                    .frame(width: 14, height: 14)
                    .overlay {
                        Text("¥")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color(red: 0.72, green: 0.45, blue: 0.10))
                    }
                    .offset(y: -4)
            }
            .frame(width: 34, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        case "groupAA":
            Circle()
                .strokeBorder(.white.opacity(0.92), lineWidth: 1.8)
                .frame(width: 38, height: 38)
                .overlay {
                    Image(systemName: "person.3.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
        default:
            let symbol = switch effectiveTransferStatus {
            case 2: "clock"
            case 3, 5: "checkmark"
            case 4: "arrow.uturn.left"
            default: "arrow.left.arrow.right"
            }
            Circle()
                .strokeBorder(.white.opacity(0.92), lineWidth: 1.8)
                .frame(width: 38, height: 38)
                .overlay {
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }
        }
    }

    private var statusBadge: String {
        switch card.kind {
        case "transfer":
            switch effectiveTransferStatus {
            case 2: return "已过期"
            case 3: return message.outgoing ? "已被接收" : "已收款"
            case 4: return "已退还"
            case 5: return "已收款（延迟到账）"
            default: return message.outgoing ? "你发起了一笔转账" : "请收款"
            }
        case "redPacket":
            return state?.label(outgoing: message.outgoing) ?? ""
        case "groupAA":
            switch card.groupAARole {
            case "creator": return "我发起的群收款"
            case "payer": return "待我付款"
            case "notInvolved": return "未涉及本账号"
            default: return ""
            }
        default:
            return ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                cardIcon
                VStack(alignment: .leading, spacing: 2) {
                    if card.kind == "transfer", let amount = card.amountText, !amount.isEmpty {
                        Text(verbatim: amount)
                            .font(.headline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                        let sub: String = {
                            if !isSettledOrExpired, let memo = card.title, !memo.isEmpty, memo != statusBadge {
                                return "\(statusBadge) · \(memo)"
                            }
                            return statusBadge
                        }()
                        Text(verbatim: sub)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                    } else {
                        Text(verbatim: card.title ?? defaultTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if !statusBadge.isEmpty {
                            Text(verbatim: statusBadge)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.90))
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)

            Divider().overlay(.white.opacity(0.22))

            Text(verbatim: footerText)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .frame(width: 236, alignment: .leading)
        .background(accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var defaultTitle: String {
        switch card.kind {
        case "redPacket": return "恭喜发财，大吉大利"
        case "groupAA": return "群收款"
        default: return message.outgoing ? "你发起了一笔转账" : "请收款"
        }
    }

    private var footerText: String {
        switch card.kind {
        case "redPacket": return "红包"
        case "groupAA":
            if let count = card.payerCount, count > 0 { return "群收款 · \(count) 人参与" }
            return "群收款"
        default: return "转账"
        }
    }
}

@MainActor
struct PaymentDetailSheet: View {
    let selection: PaymentSelection
    let store: DemoStore
    let workspace: NativeWorkspace?

    @Environment(\.dismiss) private var dismiss
    @State private var loading = false
    @State private var acting = false
    @State private var reply: PaymentServiceReply?
    @State private var errorMessage: String?
    @State private var needsSigningKey = false
    @State private var inlineSigningKey = ""
    @State private var confirmRefuse = false

    private var card: PaymentCardProjection { selection.card }
    private var message: ChatMessage { selection.message }

    var body: some View {
        NavigationStack {
            List {
                summarySection
                if card.kind == "redPacket" {
                    redPacketSection
                } else if card.kind == "transfer" {
                    transferSection
                } else {
                    groupAASection
                }
                if let errorMessage {
                    Section {
                        Text(verbatim: errorMessage).font(.footnote).foregroundStyle(.orange)
                    }
                }
                if needsSigningKey {
                    Section("配置转账签名密钥 (本机 Keychain)") {
                        SecureField("输入 32 位十六进制 WCPaySign 密钥", text: $inlineSigningKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                        Button("保存密钥并查询") {
                            if WCPaySignKeyStore.save(inlineSigningKey) {
                                needsSigningKey = false
                                errorMessage = nil
                                Task { await loadLiveStatus() }
                            } else {
                                errorMessage = "密钥格式无效：需要 32 位十六进制字符。"
                            }
                        }
                    }
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await loadLiveStatus() }
            .alert("退还转账？", isPresented: $confirmRefuse) {
                Button("确认退还", role: .destructive) { Task { await performTransfer("refuse") } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("退还后资金将原路退回给对方。")
            }
        }
    }

    private var navigationTitle: String {
        switch card.kind {
        case "redPacket": return "微信红包"
        case "groupAA": return "群收款详情"
        default: return "微信转账"
        }
    }

    private var summarySection: some View {
        Section {
            if let amount = card.amountText {
                HStack {
                    Text("金额")
                    Spacer()
                    Text(verbatim: amount).font(.title3.bold().monospacedDigit())
                }
            }
            if let title = card.title {
                HStack {
                    Text(card.kind == "redPacket" ? "祝福语" : "说明")
                    Spacer()
                    Text(verbatim: title).foregroundStyle(.secondary)
                }
            }
            if let invalid = card.invalidTime, invalid > 0 {
                HStack {
                    Text("过期时间")
                    Spacer()
                    Text(Date(timeIntervalSince1970: TimeInterval(invalid)), format: .dateTime.month().day().hour().minute())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var redPacketSection: some View {
        Section("红包状态") {
            if loading {
                ProgressView("正在核验红包状态…")
            } else if let reply {
                if let statusMess = reply.statusMess, !statusMess.isEmpty {
                    Text(verbatim: statusMess).font(.subheadline)
                }
                if let recAmount = reply.recAmount ?? reply.amount, recAmount > 0 {
                    HStack {
                        Text("已领取金额")
                        Spacer()
                        Text(String(format: "¥%.2f", Double(recAmount) / 100.0))
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(.red)
                    }
                }
                let canOpen = (reply.hbStatus == 2 || reply.hbStatus == 3) &&
                    (reply.receiveStatus == 0 || reply.receiveStatus == 1) &&
                    !(reply.timingIdentifier ?? "").isEmpty
                if canOpen, let timing = reply.timingIdentifier {
                    Button {
                        Task { await openRedPacket(timing: timing) }
                    } label: {
                        if acting { ProgressView("正在拆红包…") }
                        else { Label("拆红包", systemImage: "gift.fill").frame(maxWidth: .infinity) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.90, green: 0.30, blue: 0.22))
                    .disabled(acting)
                }
                if let records = reply.record, !records.isEmpty {
                    ForEach(records) { item in
                        HStack {
                            Text(verbatim: item.receiveName ?? "好友")
                            Spacer()
                            if let amt = item.receiveAmount {
                                Text(String(format: "¥%.2f", Double(amt) / 100.0))
                                    .font(.subheadline.monospacedDigit())
                            }
                        }
                    }
                }
            } else if card.protectedPacket != nil, workspace != nil {
                Button("刷新红包状态") { Task { await loadLiveStatus() } }
            }
            if reply != nil, card.protectedPacket != nil, workspace != nil {
                Button("刷新红包状态") { Task { await loadLiveStatus() } }
                    .font(.footnote)
                    .disabled(loading || acting)
            }
        }
    }

    private var effectiveTransferStatus: UInt8 {
        if let state = message.applicationMessage?.paymentState,
           state.kind == .transfer {
            return state.status
        }
        let initial = card.initialStatus ?? 1
        if [0, 1, 7].contains(initial), let invalid = card.invalidTime, invalid > 0,
           Date().timeIntervalSince1970 > Double(invalid) {
            return 2
        }
        return initial
    }

    private func transferStatusText(_ status: Int) -> String? {
        switch status {
        case 2000: return message.outgoing ? "待对方收款" : "待你确认收款"
        case 2001: return message.outgoing ? "对方已收款" : "已收款"
        case 2002, 2003: return "已退还"
        case 2004, 2005: return "已过期"
        default: return nil
        }
    }

    @ViewBuilder
    private var transferSection: some View {
        Section("转账操作与状态") {
            if loading {
                ProgressView("正在查询转账状态…")
            } else {
                if let desc = reply?.status_desc, !desc.isEmpty {
                    Text(verbatim: desc).font(.subheadline)
                } else if let status = reply?.trans_status, let mapped = transferStatusText(status) {
                    Text(mapped).font(.subheadline)
                } else if effectiveTransferStatus == 3 {
                    Label(message.outgoing ? "对方已收款" : "已收款", systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                } else if effectiveTransferStatus == 4 {
                    Text("已退还").font(.subheadline)
                } else if effectiveTransferStatus == 2 {
                    Text("已过期").font(.subheadline)
                }
                if let fee = reply?.fee, fee > 0 {
                    HStack {
                        Text("核验金额")
                        Spacer()
                        Text(String(format: "¥%.2f", Double(fee) / 100.0)).monospacedDigit()
                    }
                }
                let canAct = !message.outgoing && card.protectedPacket != nil && workspace != nil &&
                    (reply?.trans_status == 2000 || (reply?.trans_status == nil && [0, 1, 7].contains(effectiveTransferStatus)))
                if canAct {
                    Button {
                        Task { await performTransfer("confirm") }
                    } label: {
                        if acting { ProgressView("正在确认收款…") }
                        else { Label("确认收款", systemImage: "checkmark.circle.fill").frame(maxWidth: .infinity) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(acting)

                    Button(role: .destructive) {
                        confirmRefuse = true
                    } label: {
                        Label("退还", systemImage: "arrow.uturn.left").frame(maxWidth: .infinity)
                    }
                    .disabled(acting)
                }
                if !needsSigningKey, card.protectedPacket != nil, workspace != nil {
                    Button(reply == nil ? "查询转账状态" : "刷新转账状态") { Task { await loadLiveStatus() } }
                        .font(.footnote)
                        .disabled(loading || acting)
                }
            }
        }
    }

    private var groupAASection: some View {
        Section("群收款说明") {
            if let role = card.groupAARole {
                let roleText = switch role {
                case "creator": "我发起的群收款（成员付款后将自动入账）"
                case "payer": "我列为本笔群收款的付款人"
                default: "原消息未将本账号列为付款人"
                }
                Text(roleText).font(.subheadline)
            }
            if let count = card.payerCount, count > 0 {
                Text("参与人数：\(count) 人").font(.caption).foregroundStyle(.secondary)
            }
            Text("群收款付款需在官方微信客户端使用支付密码/面容确认。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func loadLiveStatus() async {
        if card.kind == "groupAA" { return }
        guard let workspace else {
            errorMessage = "当前账户未连接，暂无法查询状态。"
            return
        }
        guard let packet = card.protectedPacket else {
            errorMessage = "该历史消息同步于旧版本，缺少原始报文，暂无法查询或操作；新收发的转账/红包可直接查询和领取。"
            return
        }
        guard !loading else { return }
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            if card.kind == "redPacket" {
                let (key, check) = try await workspace.redPacketCheck(peer: message.threadID, messageID: message.id, packet: packet)
                reply = check
                syncRedPacketState(key: key, reply: check)
                if let ret = check.retcode, ret != 0, let msg = check.retmsg, !msg.isEmpty {
                    errorMessage = msg
                } else if check.receiveStatus == 2 || check.hbStatus == 4 || check.hbStatus == 5 {
                    if let (_, detail) = try? await workspace.redPacketDetail(peer: message.threadID, messageID: message.id, packet: packet) {
                        reply = detail
                    }
                }
            } else if card.kind == "transfer" {
                let (key, query) = try await workspace.transferQuery(
                    peer: message.threadID,
                    messageID: message.id,
                    packet: packet,
                    signingKey: WCPaySignKeyStore.readOrInitialize()
                )
                reply = query
                syncTransferState(key: key, reply: query)
                if let ret = query.retcode, ret != 0, let msg = query.retmsg, !msg.isEmpty {
                    errorMessage = msg
                }
            }
        } catch PaymentRPCError.signingKeyNotConfigured {
            needsSigningKey = true
            errorMessage = "尚未配置本机 WCPaySign 签名密钥，无法发起转账查询或收款。"
        } catch PaymentRPCError.serviceError(let reason) {
            errorMessage = "服务返回错误：\(reason)"
        } catch {
            errorMessage = "暂时无法获取最新状态，请稍后重试。"
        }
    }

    private func openRedPacket(timing: String) async {
        guard let workspace, let packet = card.protectedPacket, !acting else { return }
        acting = true
        errorMessage = nil
        defer { acting = false }
        do {
            let (key, opened) = try await workspace.redPacketOpen(
                peer: message.threadID,
                messageID: message.id,
                packet: packet,
                timingIdentifier: timing
            )
            reply = opened
            if let ret = opened.retcode, ret != 0 {
                errorMessage = opened.retmsg?.isEmpty == false ? opened.retmsg! : "拆红包返回错误 (\(ret))"
                return
            }
            syncRedPacketState(key: key, reply: opened)
            if let (_, detail) = try? await workspace.redPacketDetail(peer: message.threadID, messageID: message.id, packet: packet) {
                reply = detail
            }
        } catch PaymentRPCError.serviceError(let reason) {
            errorMessage = "拆红包失败：\(reason)"
        } catch {
            errorMessage = "拆红包失败，请稍后重试。"
        }
    }

    private func performTransfer(_ op: String) async {
        guard let workspace, let packet = card.protectedPacket, !acting else { return }
        acting = true
        errorMessage = nil
        defer { acting = false }
        do {
            let signingKey = WCPaySignKeyStore.readOrInitialize()
            let (key, res) = try await workspace.transferAction(
                peer: message.threadID,
                messageID: message.id,
                packet: packet,
                op: op,
                signingKey: signingKey
            )
            reply = res
            if let ret = res.retcode, ret != 0 {
                errorMessage = res.retmsg?.isEmpty == false ? res.retmsg! : "转账操作返回错误 (\(ret))"
                return
            }
            syncTransferState(key: key, reply: res, forcedOp: op)
            if let (qKey, latest) = try? await workspace.transferQuery(
                peer: message.threadID,
                messageID: message.id,
                packet: packet,
                signingKey: signingKey
            ) {
                reply = latest
                syncTransferState(key: qKey, reply: latest)
            }
        } catch PaymentRPCError.signingKeyNotConfigured {
            needsSigningKey = true
            errorMessage = "尚未配置本机 WCPaySign 签名密钥。"
        } catch PaymentRPCError.serviceError(let reason) {
            errorMessage = "服务返回错误：\(reason)"
        } catch {
            errorMessage = op == "confirm" ? "确认收款失败，请稍后重试。" : "退还转账失败，请稍后重试。"
        }
    }

    private func syncRedPacketState(key: String, reply: PaymentServiceReply) {
        let hbStatus = UInt8(clamping: reply.hbStatus ?? 3)
        let recStatus = UInt8(clamping: reply.receiveStatus ?? 0)
        guard (3...6).contains(hbStatus), recStatus <= 2 else { return }
        let update = PaymentUpdate(
            thread: message.threadID,
            key: key,
            sourceID: message.id,
            sequence: nil,
            stamp: UInt32(max(1, Int(Date().timeIntervalSince1970))),
            kind: .redPacket,
            status: hbStatus,
            receive: recStatus
        )
        store.recordLocalPaymentObservation(update)
    }

    private func syncTransferState(key: String, reply: PaymentServiceReply, forcedOp: String? = nil) {
        let mapped: UInt8? = if let forcedOp {
            forcedOp == "confirm" ? 3 : 4
        } else {
            switch reply.trans_status {
            case 2001: 3
            case 2002, 2003: 4
            case 2004, 2005: 2
            default: nil
            }
        }
        guard let status = mapped else { return }
        let update = PaymentUpdate(
            thread: message.threadID,
            key: key,
            sourceID: message.id,
            sequence: nil,
            stamp: UInt32(max(1, Int(Date().timeIntervalSince1970))),
            kind: .transfer,
            status: status,
            receive: nil
        )
        store.recordLocalPaymentObservation(update)
    }
}

struct WCPaySignKeySettingsRow: View {
    @State private var keyInput = ""
    @State private var configured = {
        _ = WCPaySignKeyStore.readOrInitialize()
        return WCPaySignKeyStore.read() != nil
    }()
    @State private var feedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(configured ? "已自动配置并保存至设备钥匙串" : "未配置（点击恢复默认可重新写入）")
                .font(.caption)
                .foregroundStyle(.secondary)
            SecureField("输入自定义 32 位十六进制密钥（可选）", text: $keyInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.caption.monospaced())
            HStack {
                Button("保存") {
                    if WCPaySignKeyStore.save(keyInput) {
                        configured = WCPaySignKeyStore.read() != nil
                        keyInput = ""
                        feedback = configured ? "已保存到本机钥匙串。" : "已清除密钥。"
                    } else {
                        feedback = "格式无效：需要 32 位十六进制字符。"
                    }
                }
                .buttonStyle(.borderedProminent)
                Button("恢复默认") {
                    _ = WCPaySignKeyStore.save(WCPaySignKeyStore.defaultKey)
                    configured = WCPaySignKeyStore.read() != nil
                    keyInput = ""
                    feedback = "已恢复默认密钥并保存到钥匙串。"
                }
                .buttonStyle(.bordered)
            }
            if let feedback {
                Text(verbatim: feedback).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
