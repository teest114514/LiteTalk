import AVKit
import ChatCore
import CoreImage.CIFilterBuiltins
import CryptoKit
import LocalAuthentication
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import Vision
import ImageIO
import UIKit

@MainActor
struct PrivateConversation: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace
    let thread: PrivateThread
    let returnToNormal: () -> Void
    @Environment(\.scenePhase) private var scene
    @State private var state: PrivateThread.State?
    @State private var context: LAContext?
    @State private var key: SecureEnclave.P256.KeyAgreement.PrivateKey?
    @State private var epoch = UUID()
    @State private var work: Task<Void, Never>?
    @State private var error: String?
    @State private var notice: String?
    @State private var draft = ""
    @State private var cardImport = ""
    @State private var cardPhoto: PhotosPickerItem?
    @State private var cardSheet: CardDisplay?
    @State private var showReset = false
    @State private var showDestroy = false
    @State private var showSettings = false
    @State private var destroying = false
    @State private var pendingDestruction = false
    @State private var fingerprintChecked = false
    @State private var importer = false
    @State private var kind: PrivateMessageCodec.Kind = .file
    @State private var pending: PrivateMessageCodec.Content?
    @State private var recorder: AVAudioRecorder?
    @State private var recordURL: URL?
    @State private var preview: Preview?
    @State private var previewURL: URL?
    @State private var records: [PrivateThread.Record] = []
    @State private var remote: [ChatMessage] = []
    @State private var recalled: [PrivateMessageCodec.AttachmentIdentity: Date] = [:]
    @State private var pageOffset = 0
    @State private var more = false
    @State private var deletion: PrivateThread.Record?

    private struct CardDisplay: Identifiable {
        let id = UUID()
        let value: String
    }
    private struct Preview: Identifiable {
        let id = UUID()
        let value: PrivateMessageCodec.Content
        let animation: StickerFrames?
        let player: AVPlayer?
    }

    private var connected: Bool {
        workspace.connectedInboxLease(store: store) != nil && workspace.account == thread.account &&
        store.isCachedOrdinaryContact(thread.peer)
    }
    private var unlocked: Bool { connected && !pendingDestruction && thread.destroyCutoff == nil && key != nil && context != nil }
    private var ready: Bool { unlocked && state?.pair != nil }
    private struct HistoryRevision: Equatable {
        let cursor: [UInt8]
        let media: UUID
    }
    private var revision: HistoryRevision? {
        ready ? .init(cursor: store.snapshot.cursor, media: workspace.downloadQueueRevision) : nil
    }
    private var currentRecords: [PrivateThread.Record] {
        guard let digest = state?.pair?.digest else { return [] }
        return records.filter { ($0.pairDigest == digest || $0.pairDigest == nil) && !thread.deleted($0.id) }
    }

    private var baseView: some View {
        Group {
            if !connected {
                ContentUnavailableView("私密会话已锁定", systemImage: "lock", description: Text("请先恢复此账号的连接。"))
            } else if pendingDestruction || thread.destroyCutoff != nil {
                VStack(spacing: 16) {
                    Image(systemName: "lock.shield").font(.system(size: 40))
                    Text("私密会话已锁定，销毁尚未完成").font(.headline)
                    if destroying { ProgressView("正在清理本机内容…") }
                    else { Button("验证 Face ID 并继续销毁") { destroy() }.buttonStyle(.borderedProminent) }
                    if let error { Text(error).foregroundStyle(.secondary) }
                }.padding()
            } else if !unlocked {
                VStack(spacing: 18) {
                    Image(systemName: "lock.shield").font(.system(size: 40))
                    Text("私密会话已锁定").font(.headline)
                    if let error { Text(error).foregroundStyle(.secondary) }
                    Button(state == nil ? "创建配对并验证 Face ID" : "使用 Face ID 解锁", systemImage: "faceid") {
                        unlock()
                    }.buttonStyle(.borderedProminent).disabled(work != nil)
                    if state == nil {
                        Text("配对仅限本机。换机、重录 Face ID 或密钥丢失后，旧记录无法恢复。")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    if state != nil {
                        Button("重置本机配对", role: .destructive) { showReset = true }
                        Button("销毁私密会话", role: .destructive) { showDestroy = true }.disabled(work != nil)
                    }
                }
                .padding()
            } else {
                Form {
                    if state?.pair == nil { pairing } else { history; composer }
                    if let notice { Text(notice).foregroundStyle(.secondary) }
                    if let error { Text(error).foregroundStyle(.orange) }
                    if work != nil { ProgressView() }
                }
            }
        }
        .privacySensitive()
        .overlay { if scene != .active && cardSheet == nil { Rectangle().fill(.background).ignoresSafeArea() } }
        .navigationTitle("私密 · " + store.currentTitle(chat))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !pendingDestruction && thread.destroyCutoff == nil {
                    Menu {
                        Button("聊天设置", systemImage: "gearshape") { showSettings = true }
                        Button("切换到普通模式") { lock(); returnToNormal() }
                        if state != nil {
                            Button("销毁私密会话", role: .destructive) { showDestroy = true }.disabled(work != nil)
                        }
                    } label: { Label("聊天设置", systemImage: "ellipsis.circle") }
                }
            }
        }
        .navigationDestination(isPresented: $showSettings) {
            ThreadPreferencesPanel(chat: chat, store: store, workspace: workspace)
        }
        .task {
            pendingDestruction = thread.destroyCutoff != nil
            state = try? thread.load()
        }
        .task(id: revision) {
            if ready { await reloadHistory(reset: true) }
        }
        .task(id: ready ? store.privateRecallIDs(in: thread.peer) : nil) {
            guard ready else { return }
            let session = epoch
            // A sync commit can supersede the first read; keep existing labels
            // while retrying rather than clearing them on a transient error.
            for attempt in 0..<2 {
                do {
                    let result = try await store.privateFileRecalls(thread: thread.peer)
                    if current(session), ready { recalled = result }
                    break
                } catch {
                    if attempt == 0 { try? await Task.sleep(for: .milliseconds(150)) }
                    if !current(session) { return }
                }
            }
        }
        .onDisappear { lock() }
        .onChange(of: connected) { _, value in if !value { lock() } }
        .onChange(of: workspace.pausesAutomaticMediaForCall) { _, value in
            if value {
                stopRecording()
                if let recordURL { try? FileManager.default.removeItem(at: recordURL) }
                recordURL = nil
                dismissPreview()
            }
        }
        .onChange(of: scene) { _, value in
            if value == .background { lock() }
            else if value != .active { dismissPreview() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in lock() }
    }

    var body: some View { securedView }

    private var securedView: some View {
        baseView
        .sheet(item: $cardSheet) { cardView($0) }
        .sheet(item: $preview, onDismiss: dismissPreview) { previewView($0) }
        .alert("重置本机配对？", isPresented: $showReset) {
            Button("重置", role: .destructive) { reset() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧密钥将永久失效。旧密文不会上传、恢复或自动删除；可在重新配对后清理本机副本。")
        }
        .alert("销毁此联系人的私密会话？", isPresented: $showDestroy) {
            Button("验证 Face ID 并销毁", role: .destructive) { destroy() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("永久移除本机的私密消息、密文缓存和配对凭据，完成后返回普通模式。普通聊天不受影响；不会撤回微信端文件或删除对方副本。")
        }
        .alert("删除这条私密记录？", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
            Button("从本机删除", role: .destructive) {
                if let deletion, unlocked {
                    do { try thread.delete(deletion); records = try thread.records() }
                    catch { self.error = "未能删除本机密文。" }
                }
                deletion = nil
            }
            Button("取消", role: .cancel) { deletion = nil }
        } message: { Text("只删除本机副本，不撤回微信文件或删除对方的记录。") }
        .fileImporter(isPresented: $importer, allowedContentTypes: types(kind)) { result in
            guard ready, let url = try? result.get() else { return }
            let selected = kind
            run { session in
                let content = try await Task.detached(priority: .utility) { try Self.readInput(url, as: selected) }.value
                guard current(session) else { return }
                pending = content
            }
        }
    }

    private func cardView(_ card: CardDisplay) -> some View {
            NavigationStack {
                VStack(spacing: 20) {
                    if let image = qr(card.value) {
                        Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                            .frame(width: 245, height: 245).padding(16).background(.white)
                    }
                    Text("仅此一次。关闭后不能再次展示。").font(.footnote)
                }
                .padding()
                .navigationTitle("配对二维码")
                .toolbar { Button("关闭") { cardSheet = nil } }
                .overlay { if scene != .active { Rectangle().fill(.background).ignoresSafeArea() } }
            }
            .privacySensitive()
    }

    private func previewView(_ item: Preview) -> some View {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if item.value.kind == .text {
                            Text(verbatim: String(decoding: item.value.bytes, as: UTF8.self))
                        } else if let animation = item.animation {
                            TimelineView(.animation(minimumInterval: 1 / 30)) { frame in
                                Image(decorative: animation.images[animation.frameIndex(at: frame.date.timeIntervalSinceReferenceDate)], scale: 1)
                                    .resizable().scaledToFit()
                            }
                        } else if let player = item.player {
                            OfflinePrivatePlayer(player: player).frame(minHeight: item.value.kind == .voice ? 100 : 260)
                            Button("播放", systemImage: "play.fill") { player.play() }
                        } else {
                            Text(verbatim: item.value.name)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(item.value.bytes.count), countStyle: .file))
                            if item.value.bytes.count <= 64 * 1024,
                               let text = String(data: item.value.bytes, encoding: .utf8),
                               !text.unicodeScalars.contains(where: { $0.value == 0 }) {
                                Text(verbatim: text)
                            } else {
                                Text("文件已解密并校验。不调用外部预览或导出。").font(.footnote)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .navigationTitle(AppLanguage.text(String.LocalizationValue(item.value.kind.title)))
                .toolbar { Button("关闭") { dismissPreview() } }
                .overlay { if scene != .active { Rectangle().fill(.background).ignoresSafeArea() } }
            }
            .privacySensitive()
    }

    private var pairing: some View {
        Section("线下配对") {
            if state == nil {
                Button("创建本机配对凭据") { create() }
                Text("私钥不会展示、复制或备份。换机、重录 Face ID 或密钥丢失后，旧记录无法恢复。")
                    .font(.footnote)
            } else {
                if state?.offered == false {
                    Button("仅展示一次二维码") { offer(copy: false) }
                    Button("仅复制一次公钥名片") { offer(copy: true) }
                } else {
                    Text("本机公钥名片已领取，不能再次显示或复制。").font(.footnote)
                }
                if state?.remote == nil {
                    TextField("粘贴对方的公钥名片", text: $cardImport)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("导入名片") { importCard(cardImport) }.disabled(cardImport.isEmpty)
                    PhotosPicker("从照片读取对方二维码", selection: $cardPhoto, matching: .images)
                        .onChange(of: cardPhoto) { _, item in
                            guard let item else { return }
                            run { session in
                                guard let data = try await item.loadTransferable(type: Data.self), data.count <= 8 * 1024 * 1024,
                                      current(session) else { return }
                                let request = VNDetectBarcodesRequest()
                                request.symbologies = [.qr]
                                try VNImageRequestHandler(data: data).perform([request])
                                guard let hits = request.results, hits.count == 1, let value = hits[0].payloadStringValue
                                else { throw PrivateThread.Issue.unavailable }
                                importCard(value)
                                cardPhoto = nil
                            }
                        }
                } else if let state, let remote = state.remote,
                          let pair = try? PrivateMessageCodec.Pair(local: state.local, remote: remote) {
                    Text(pair.fingerprint).font(.system(.body, design: .monospaced))
                    Toggle("已通过线下渠道核对完整指纹", isOn: $fingerprintChecked)
                    Button("启用私密会话") {
                        guard fingerprintChecked, state.offered, unlocked else { return }
                        var next = state
                        next.confirmed = true
                        persist(next)
                    }.disabled(!fingerprintChecked || !state.offered)
                }
                Button("重置本机配对", role: .destructive) { showReset = true }
                Button("销毁私密会话", role: .destructive) { showDestroy = true }.disabled(work != nil)
            }
        }
    }

    private var history: some View {
        Section {
            if currentRecords.isEmpty && remote.isEmpty && recalled.isEmpty { Text("暂无私密文件").foregroundStyle(.secondary) }
            let listed = currentRecords
            let covered = Set(listed.map(\.id))
            let savedAttachments = Set(records.compactMap(\.attachment))
            let missingRecalled = recalled.filter { !savedAttachments.contains($0.key) && !thread.deleted($0.key.id) }
                .sorted { $0.value > $1.value }.prefix(60).map { $0 }
            ForEach(listed, id: \.storageID) { item in
                HStack {
                    Button {
                        show(item)
                    } label: {
                        VStack(alignment: .leading) {
                            Label(item.outgoing ? "本机 · 已加密内容" : "收到 · 加密文件", systemImage: "lock.doc")
                            Text(item.date, format: .dateTime.month().day().hour().minute()).font(.caption)
                            if isRecalled(item) {
                                Label("已撤回 · 查看本机副本", systemImage: "arrow.uturn.backward")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.buttonStyle(.borderless)
                    Spacer()
                    if item.outgoing, !isRecalled(item),
                       store.privateFileRetry(thread: thread.peer, filename: PrivateMessageCodec.filename(item.id)) != nil {
                        Button("重试") { retry(item) }.buttonStyle(.borderless)
                    }
                    Button("删除", systemImage: "trash") { deletion = item }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            ForEach(remote.filter { row in
                guard let name = row.attachedFile?.name, let id = PrivateMessageCodec.id(for: name) else { return false }
                return !store.isRecalled(row.serviceKey) && !covered.contains(id) && !thread.deleted(id)
            }, id: \.key) { row in
                Button("获取加密文件", systemImage: "arrow.down.circle") { fetch(row) }
            }
            ForEach(missingRecalled, id: \.key) { _, date in
                VStack(alignment: .leading) {
                    Label("已撤回 · 无本机副本", systemImage: "arrow.uturn.backward")
                    Text(date, format: .dateTime.month().day().hour().minute()).font(.caption)
                }.foregroundStyle(.secondary)
            }
            if more { Button("更早的加密文件") { run { _ in await reloadHistory(reset: false) } } }
            let old = records.filter { $0.pairDigest != nil && $0.pairDigest != state?.pair?.digest }
            if !old.isEmpty {
                DisclosureGroup("旧配对密文（不能解密）") {
                    ForEach(old, id: \.storageID) { record in
                        Button(role: .destructive) { deletion = record } label: {
                            Text(record.date, format: .dateTime.year().month().day().hour().minute())
                        }
                    }
                }
            }
        } header: { Text("私密记录") } footer: {
            let occupied = records.reduce(Int64(0)) { $0 + Int64($1.bytes ?? 0) }
            Text("密文大小：" + ByteCountFormatter.string(fromByteCount: occupied, countStyle: .file))
            Text("不随普通缓存清理。微信仍能看到发送时间、联系人和文件大小。")
        }
    }

    private var composer: some View {
        Section {
            TextField("输入私密文字", text: $draft, axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("加密发送文字", systemImage: "lock.fill") {
                send(.init(kind: .text, name: "文字.txt", bytes: Data(draft.utf8)))
            }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || work != nil)
            Menu("选取媒体或文件") {
                ForEach(PrivateMessageCodec.Kind.allCases.filter { $0 != .text }) { selection in
                    Button(selection.title) { kind = selection; importer = true }
                }
            }.disabled(work != nil || recorder != nil)
            if recorder != nil {
                Button("结束录音") { finishRecording() }
            } else {
                Button("录制私密语音", systemImage: "mic") { startRecording() }.disabled(work != nil || workspace.pausesAutomaticMediaForCall)
            }
            if let pending {
                Text(verbatim: pending.name).lineLimit(2)
                Button("加密发送") { send(pending) }.disabled(work != nil)
                Button("移除待发文件", role: .cancel) { self.pending = nil }
            }
            Button("销毁私密会话", role: .destructive) { showDestroy = true }.disabled(work != nil)
        } header: { Text("私密发送") } footer: {
            Text("单条内容上限 15 MiB。发送失败不会改发明文。群聊、通话和其他消息类型不支持。")
        }
    }

    private func current(_ session: UUID) -> Bool {
        session == epoch && !Task.isCancelled && connected && scene != .background
    }

    private func run(_ action: @escaping @MainActor (UUID) async throws -> Void) {
        guard work == nil, connected, scene == .active else { return }
        let session = epoch
        error = nil
        work = Task {
            defer { if session == epoch { work = nil } }
            do { try await action(session) }
            catch is CancellationError {}
            catch { if current(session) { self.error = AppLanguage.text("操作未完成。请检查配对、文件大小、连接或可用空间。") } }
        }
    }

    private func unlock() {
        run { session in
            let auth = try await PrivateThread.authenticate()
            guard current(session) else { auth.invalidate(); return }
            state = try thread.load()
            let opened = if state == nil { try thread.create(auth) } else { (state!, try thread.key(auth)) }
            context = auth
            state = opened.0
            key = opened.1
        }
    }

    private func create() {
        guard let context, unlocked, state == nil, let pair = try? thread.create(context) else { return }
        state = pair.0
        key = pair.1
    }

    private func reset() {
        run { session in
            let auth = try await PrivateThread.authenticate()
            defer { auth.invalidate() }
            guard current(session) else { return }
            try thread.reset(authenticatedBy: auth)
            lock()
            state = nil
            notice = AppLanguage.text("已重置。下次解锁时生成新凭据。")
        }
    }

    private func destroy() {
        guard !destroying, work == nil, connected, scene == .active else { return }
        let session = epoch
        destroying = true
        error = nil
        Task { @MainActor in
            defer { destroying = false }
            do {
                let auth = try await PrivateThread.authenticate()
                defer { auth.invalidate() }
                guard current(session) else { return }
                let cutoff = thread.beginDestruction()
                pendingDestruction = true
                discardCopiedCard()
                lock(cancelWork: false)
                try thread.reset(authenticatedBy: auth)
                state = nil
                try await workspace.destroyPrivateConversation(thread, store: store, cutoff: cutoff)
                pendingDestruction = false
                returnToNormal()
            } catch is CancellationError {}
            catch {
                if pendingDestruction {
                    self.error = AppLanguage.text("本机清理尚未完成，内容保持锁定。请稍后验证 Face ID 并继续销毁。")
                } else if current(session) {
                    self.error = AppLanguage.text("未通过 Face ID，未执行销毁。")
                }
            }
        }
    }

    private func discardCopiedCard() {
        let clipboard = UIPasteboard.general
        let ownership = thread.modeKey + ".clipboard"
        let saved = UserDefaults.standard.object(forKey: ownership) as? Int
        if saved == clipboard.changeCount, let card = (try? thread.load())?.local.serialized,
           clipboard.string == card { clipboard.items = [] }
        UserDefaults.standard.removeObject(forKey: ownership)
    }

    private func persist(_ state: PrivateThread.State) {
        do { try thread.save(state); self.state = state }
        catch { self.error = AppLanguage.text("无法保存配对状态。") }
    }

    private func offer(copy: Bool) {
        guard unlocked, var next = state, !next.offered, let card = next.local.serialized else { return }
        next.offered = true
        do {
            try thread.save(next)
            state = next
            if copy {
                UIPasteboard.general.setItems([[UTType.plainText.identifier: card]], options: [
                    .localOnly: true, .expirationDate: Date().addingTimeInterval(90)
                ])
                UserDefaults.standard.set(UIPasteboard.general.changeCount, forKey: thread.modeKey + ".clipboard")
                notice = AppLanguage.text("公钥名片已复制一次，90 秒后过期。")
            } else { cardSheet = .init(value: card) }
        } catch { self.error = AppLanguage.text("无法保存领取状态，未显示凭据。") }
    }

    private func importCard(_ value: String) {
        guard unlocked, var next = state, next.remote == nil else { return }
        do {
            let card = try PrivateMessageCodec.Card.parse(value, from: thread.peer, to: thread.account)
            _ = try PrivateMessageCodec.Pair(local: next.local, remote: card)
            next.remote = card
            try thread.save(next)
            state = next
            cardImport = ""
        } catch { self.error = AppLanguage.text("此名片无效、不是该联系人签发给你的名片，或无法保存。") }
    }

    private func qr(_ value: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        guard let output = filter.outputImage,
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func reloadHistory(reset: Bool) async {
        let session = epoch
        guard ready else { return }
        let cursor = reset ? 0 : pageOffset
        do {
            let stored = try await Task.detached(priority: .utility) { try thread.records() }.value
            let rows = try await store.privateFileRows(thread: thread.peer, offset: cursor)
            guard current(session), ready else { return }
            records = stored
            var seen = Set<MessageKey>()
            remote = ((reset ? [] : remote) + rows).filter { seen.insert($0.key).inserted }
            pageOffset = cursor + rows.count
            more = rows.count == 60
        } catch is CancellationError {}
        catch { if current(session) { self.error = AppLanguage.text("暂时无法读取加密文件列表。") } }
    }

    private func send(_ value: PrivateMessageCodec.Content) {
        run { session in
            guard let pair = state?.pair, let key, ready,
                  let scope = workspace.foregroundInboxScope(store: store),
                  value.kind != .text || value.bytes.count <= 64 * 1024 else { throw PrivateThread.Issue.unavailable }
            let id = UUID()
            let ciphertext = try PrivateMessageCodec.seal(value, id: id, pair: pair, key: key)
            let item = try thread.retain(ciphertext, id: id, outgoing: true, date: .now)
            guard current(session), ready else { return }
            if value.kind == .text { draft = "" } else { pending = nil }
            records.insert(item, at: 0)
            let file = try OutgoingFile(name: PrivateMessageCodec.filename(id), bytes: ciphertext)
            let ok = await store.sendPrivateFile(file, to: thread.peer, using: workspace, permitted: {
                current(session) && ready && workspace.foregroundInboxScope(store: store) == scope
            })
            guard current(session) else { return }
            notice = ok ? AppLanguage.text("加密文件已提交。") : AppLanguage.text("未确认送达。已保留相同密文；仅在发送记录允许时重试。")
        }
    }

    private func isRecalled(_ item: PrivateThread.Record) -> Bool {
        item.attachment.map { recalled[$0] != nil } ?? false
    }

    private func retry(_ item: PrivateThread.Record) {
        run { session in
            let filename = PrivateMessageCodec.filename(item.id)
            guard ready, !isRecalled(item), let reviewed = store.privateFileRetry(thread: thread.peer, filename: filename),
                  let scope = workspace.foregroundInboxScope(store: store), let pair = state?.pair, let key else { return }
            let bytes = try thread.bytes(item)
            _ = try PrivateMessageCodec.open(bytes, id: item.id, pair: pair, key: key, outgoing: true)
            let file = try OutgoingFile(name: filename, bytes: bytes)
            let result = await store.submitReviewedFileRetry(reviewed, selected: .ordinary(file),
                confirmedRecipient: thread.peer, permitted: {
                    current(session) && ready && workspace.foregroundInboxScope(store: store) == scope
                }, using: workspace, privateSubmit: { intent in
                    await workspace.submitPrivateFile(intent, permitted: {
                        current(session) && ready && workspace.foregroundInboxScope(store: store) == scope
                    })
                })
            if current(session) { notice = result.message ?? AppLanguage.text("已记录本次重试，请查看发送状态。") }
        }
    }

    private func fetch(_ row: ChatMessage) {
        run { session in
            guard ready, !store.isRecalled(row.serviceKey), let file = store.file(for: row.key), file.name == row.attachedFile?.name,
                  let id = PrivateMessageCodec.id(for: file.name), let size = file.byteCount,
                  size <= UInt64(PrivateMessageCodec.maxEnvelope), !thread.deleted(id) else { throw PrivateThread.Issue.unavailable }
            let staging = try AttachmentStaging(file: file, readable: true)
            try await workspace.downloadFile(row.key, into: staging, permits: {
                current(session) && ready && !store.isRecalled(row.serviceKey)
            })
            guard current(session), ready, !store.isRecalled(row.serviceKey) else { return }
            let bytes = try staging.readBoundedCopy(at: staging.url, confirmedBytes: size, maximum: PrivateMessageCodec.maxEnvelope)
            guard let pair = state?.pair, let key else { return }
            let decoded = try PrivateMessageCodec.open(bytes, id: id, pair: pair, key: key, outgoing: row.outgoing)
            let item = try thread.retain(bytes, id: id, outgoing: row.outgoing, date: Date(timeIntervalSince1970: row.timestamp))
            records = try thread.records()
            try await display(decoded, record: item, session: session)
        }
    }

    private func show(_ item: PrivateThread.Record) {
        run { session in
            guard ready, let pair = state?.pair, let key, !thread.deleted(item.id) else { return }
            let message = try PrivateMessageCodec.open(thread.bytes(item), id: item.id, pair: pair, key: key, outgoing: item.outgoing)
            try await display(message, record: item, session: session)
        }
    }

    private func display(_ value: PrivateMessageCodec.Content, record: PrivateThread.Record, session: UUID) async throws {
        guard current(session), ready else { return }
        try thread.acceptOpened(record)
        dismissPreview()
        var frames: StickerFrames?
        var player: AVPlayer?
        var file: URL?
        if value.kind == .sticker {
            frames = try await StickerFrames.presentation(value.bytes)
        } else if value.kind == .picture {
            guard let source = CGImageSourceCreateWithData(value.bytes as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 1400
                  ] as CFDictionary) else { throw PrivateMessageCodec.Invalid.malformed }
            frames = .init(images: [image], ends: [1])
        } else if value.kind == .voice || value.kind == .video {
            let ext = URL(fileURLWithPath: value.name).pathExtension.lowercased()
            guard (value.kind == .voice ? ["m4a", "wav", "aac", "mp3"] : ["mp4", "mov", "m4v"]).contains(ext)
            else { throw PrivateMessageCodec.Invalid.malformed }
            let path = try thread.playbackDirectory()
                .appendingPathComponent(UUID().uuidString + "." + ext)
            try value.bytes.write(to: path, options: [.atomic, .completeFileProtection])
            file = path
            player = AVPlayer(url: path)
        }
        guard current(session), ready else {
            if let file { try? FileManager.default.removeItem(at: file) }
            return
        }
        previewURL = file
        preview = .init(value: value, animation: frames, player: player)
    }

    private func dismissPreview() {
        preview?.player?.pause()
        preview = nil
        if let previewURL { try? FileManager.default.removeItem(at: previewURL) }
        previewURL = nil
    }

    private func types(_ kind: PrivateMessageCodec.Kind) -> [UTType] {
        switch kind {
        case .picture, .sticker: [.image]
        case .video: [.movie]
        case .voice: [.audio]
        default: [.item]
        }
    }

    nonisolated private static func readInput(_ url: URL, as kind: PrivateMessageCodec.Kind) throws -> PrivateMessageCodec.Content {
        let ext = url.pathExtension.lowercased()
        if kind == .video && !["mp4", "mov", "m4v"].contains(ext) { throw PrivateMessageCodec.Invalid.malformed }
        if kind == .voice && !["m4a", "wav", "aac", "mp3"].contains(ext) { throw PrivateMessageCodec.Invalid.malformed }
        let data = try OutgoingFile.read(url, limit: kind == .sticker ? StickerFrames.receiveLimit :
                                         PrivateMessageCodec.maxPayload).bytes
        if kind == .sticker { _ = try StickerFrames.decode(data, onlyGIF: false) }
        return .init(kind: kind, name: url.lastPathComponent, bytes: data)
    }

    private func startRecording() {
        run { session in
            guard ready, !workspace.pausesAutomaticMediaForCall,
                  await AVAudioApplication.requestRecordPermission(), current(session) else { throw PrivateThread.Issue.unavailable }
            let url = try thread.playbackDirectory()
                .appendingPathComponent(UUID().uuidString + ".m4a")
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            do {
                try audio.setActive(true)
                let capture = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000,
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000
                ])
                // Apply file protection before invoking recording.
                guard capture.prepareToRecord() else { throw PrivateThread.Issue.storage }
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
                guard capture.record(forDuration: 120) else { throw PrivateThread.Issue.storage }
                recorder = capture
                recordURL = url
            } catch {
                try? audio.setActive(false, options: .notifyOthersOnDeactivation)
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }

    private func stopRecording() {
        if let recorder {
            recorder.stop()
            self.recorder = nil
            if !workspace.pausesAutomaticMediaForCall {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    private func finishRecording() {
        stopRecording()
        guard ready, let recordURL else { return }
        defer { try? FileManager.default.removeItem(at: recordURL); self.recordURL = nil }
        do {
            let captured = try Self.readInput(recordURL, as: .voice)
            pending = .init(kind: .voice, name: "私密语音.m4a", bytes: captured.bytes)
        } catch { self.error = AppLanguage.text("无法读取录音。") }
    }

    private func lock(cancelWork: Bool = true) {
        epoch = UUID()
        if cancelWork { work?.cancel() }
        work = nil
        context?.invalidate()
        context = nil
        key = nil
        draft = ""
        pending = nil
        cardImport = ""
        cardPhoto = nil
        cardSheet = nil
        fingerprintChecked = false
        error = nil
        notice = nil
        records = []
        remote = []
        recalled = [:]
        pageOffset = 0
        more = false
        importer = false
        dismissPreview()
        stopRecording()
        if let recordURL { try? FileManager.default.removeItem(at: recordURL) }
        recordURL = nil
    }
}


/// A local player layer does not expose system PiP or AirPlay controls.
private struct OfflinePrivatePlayer: UIViewRepresentable {
    let player: AVPlayer
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var surface: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        player.allowsExternalPlayback = false
        view.surface.player = player
        view.surface.videoGravity = .resizeAspect
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {
        if view.surface.player !== player { view.surface.player = player }
    }
    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.surface.player?.pause()
        view.surface.player = nil
    }
}
