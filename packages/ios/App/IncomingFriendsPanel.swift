import SwiftUI

private extension FriendRequestDirection {
    var title: LocalizedStringKey {
        switch self {
        case .all: "全部"
        case .incoming: "收到"
        case .outgoing: "发出"
        }
    }
}

@MainActor
struct IncomingFriendsPanel: View {
    let workspace: NativeWorkspace
    let store: DemoStore

    @Environment(\.scenePhase) private var scene
    @State private var direction: FriendRequestDirection = .all
    @State private var query = ""

    private var connected: Bool { workspace.phase == .connected && workspace.inbox === store }

    var body: some View {
        Group {
            if connected {
                let rows = store.friendRequestRows(direction, query: query)
                let searching = !PeerSearchQuery(query).isEmpty
                List {
                    Section {
                        Picker("申请方向", selection: $direction) {
                            ForEach(FriendRequestDirection.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                    }
                    Section {
                        if rows.isEmpty {
                            if searching {
                                ContentUnavailableView.search
                            } else {
                                ContentUnavailableView("暂无申请记录", systemImage: "person.crop.circle.badge.plus",
                                                       description: Text("下拉同步微信返回的记录。"))
                            }
                        }
                        ForEach(rows, id: \.peerKey) { event in
                            NavigationLink {
                                IncomingFriendDetail(peer: event.peer, workspace: workspace, store: store,
                                                     mayReviewIncoming: event.incoming)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "person.crop.circle.fill")
                                        .font(.title2).foregroundStyle(.teal).accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: event.peer).font(.headline)
                                        Text(verbatim: event.greeting.isEmpty ? String(localized: "好友申请") : event.greeting)
                                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    Spacer(minLength: 8)
                                    VStack(alignment: .trailing, spacing: 4) {
                                        FriendDirectionLabel(incoming: event.incoming)
                                        if store.canAcceptFriend(event) {
                                            Text("待处理").font(.caption.weight(.semibold)).foregroundStyle(.teal)
                                        }
                                    }
                                }
                                .padding(.vertical, 5)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    } footer: {
                        Text("仅显示同步到这台 iPhone 的记录。发出不代表对方已接受。")
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: "搜索账号或验证消息")
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await workspace.refresh() }
            } else {
                ContentUnavailableView("账户已断开", systemImage: "lock")
            }
        }
        .navigationTitle("新的朋友")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scene) { _, phase in
            if phase == .background { query = "" }
        }
    }
}

private struct FriendDirectionLabel: View {
    let incoming: Bool

    var body: some View {
        Label {
            Text(incoming ? FriendRequestDirection.incoming.title : FriendRequestDirection.outgoing.title)
        } icon: {
            Image(systemName: incoming ? "arrow.down.left" : "arrow.up.right")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

@MainActor
struct IncomingFriendDetail: View {
    let peer: String
    let workspace: NativeWorkspace
    let store: DemoStore
    var mayReviewIncoming = true

    @Environment(\.scenePhase) private var scene
    @State private var privacy = FriendPrivacy()
    @State private var selection: PendingAcceptance?
    @State private var confirm = false
    @State private var historyDeletion: PendingHistoryDeletion?
    @State private var confirmDeletion = false
    @State private var deletedHistory = false
    @State private var working = false
    @State private var note: String?
    @State private var generation = UUID()

    private struct PendingAcceptance {
        let event: IncomingFriendEvent
        let privacy: FriendPrivacy
    }

    private struct PendingHistoryDeletion {
        let target: FriendHistoryDeletion
        let accountLease: UUID
        let displayPeer: String
    }

    private var connected: Bool { workspace.phase == .connected && workspace.inbox === store }

    var body: some View {
        Group {
            let history = store.friendHistory(for: peer, direction: .all)
            let latestIncoming = mayReviewIncoming ? history.first(where: \.incoming) : nil
            if connected, let head = history.first {
                Form {
                    Section("申请账号") {
                        Label {
                            Text(verbatim: head.peer).font(.headline).textSelection(.enabled)
                        } icon: {
                            Image(systemName: "person.crop.circle.fill").foregroundStyle(.teal)
                        }
                        if latestIncoming != nil, let record = store.friendAcceptance(for: peer) {
                            Text(status(record.outcome))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let latest = latestIncoming, store.canAcceptFriend(latest) {
                        Section {
                            DisclosureGroup("朋友圈权限（可选）") {
                                Toggle("仅聊天", isOn: $privacy.chatsOnly)
                                if !privacy.chatsOnly {
                                    Toggle("不让对方看我的朋友圈", isOn: $privacy.hideMyPosts)
                                    Toggle("不看对方的朋友圈", isOn: $privacy.hideTheirPosts)
                                }
                            }
                            .onChange(of: privacy.chatsOnly) { _, value in
                                if value { privacy.hideMyPosts = false; privacy.hideTheirPosts = false }
                            }
                            Button {
                                selection = .init(event: latest, privacy: privacy)
                                confirm = true
                            } label: {
                                Label("接受好友申请", systemImage: "person.badge.plus")
                                    .frame(minHeight: 44)
                            }
                            .disabled(working)
                        }
                    } else if let latest = latestIncoming,
                              store.friendAcceptance(for: peer)?.outcome.blocksAnotherRequest != true {
                        Section {
                            Text(latest.fresh(at: Date()) ? String(localized: "这条申请目前不能接受。") : String(localized: "这条申请已不在可接受的时间内。"))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if working || note != nil {
                        Section {
                            if working { ProgressView("正在提交…") }
                            if let note { Text(verbatim: note).font(.footnote).foregroundStyle(.secondary) }
                        }
                    }
                    Section("申请记录") {
                        ForEach(history) { event in
                            VStack(alignment: .leading, spacing: 5) {
                                FriendDirectionLabel(incoming: event.incoming)
                                Text(verbatim: event.greeting.isEmpty ? String(localized: "没有填写验证消息") : event.greeting)
                                    .font(.body).textSelection(.enabled)
                                Text(event.date, format: .dateTime.month().day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    deletionSection(for: head)
                }
            } else if connected, deletedHistory {
                ContentUnavailableView("已删除本机申请记录", systemImage: "checkmark.circle",
                                       description: Text("微信上的申请和好友关系没有改变。"))
            } else {
                ContentUnavailableView("申请已不可查看", systemImage: "person.crop.circle.badge.exclamationmark")
            }
        }
        .navigationTitle("好友申请")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("接受好友申请？", isPresented: $confirm, titleVisibility: .visible, presenting: selection) { frozen in
            Button("确认接受") { accept(frozen) }
            Button(String(localized: "取消"), role: .cancel) { selection = nil }
        } message: { frozen in
            Text(String(localized: "friends.request.accept", defaultValue: "准备接受「\(frozen.event.peer)」的申请。"))
        }
        .onChange(of: scene) { _, phase in
            if phase == .background { resetSelection() }
        }
        .onChange(of: connected) { _, available in
            if !available { resetSelection() }
        }
        .onDisappear(perform: resetSelection)
    }

    private func deletionSection(for head: IncomingFriendEvent) -> some View {
        Section {
            Button(role: .destructive) {
                guard scene == .active, !working,
                      let lease = workspace.shortcutDraftScope(store: store),
                      let target = store.friendHistoryDeletion(for: head.peer) else { return }
                historyDeletion = .init(target: target, accountLease: lease, displayPeer: head.peer)
                confirmDeletion = true
            } label: {
                Label("删除本机申请记录", systemImage: "trash")
                    .frame(minHeight: 44)
            }
            .disabled(working)
            .confirmationDialog("删除本机申请记录？", isPresented: $confirmDeletion, titleVisibility: .visible,
                                presenting: historyDeletion) { frozen in
                Button("删除本机记录", role: .destructive) { deleteHistory(frozen) }
                Button(String(localized: "取消"), role: .cancel) { historyDeletion = nil }
            } message: { frozen in
                Text(String(localized: "friends.request.deleteLocal", defaultValue: "将删除这台 iPhone 与「\(frozen.displayPeer)」的 \(frozen.target.count) 条申请记录。不会拒绝或撤回申请，也不会删除联系人。"))
            }
        } footer: {
            Text("仅删除这台 iPhone 上的申请记录，不影响聊天记录或好友关系。")
        }
    }

    private func deleteHistory(_ frozen: PendingHistoryDeletion) {
        defer { historyDeletion = nil }
        guard scene == .active, !working, let current = historyDeletion,
              current.target == frozen.target, current.accountLease == frozen.accountLease,
              workspace.shortcutDraftScope(store: store) == frozen.accountLease else { return }
        let result = store.deleteFriendHistory(frozen.target)
        note = result.failureMessage
        if result == .deleted {
            deletedHistory = true
            selection = nil
            confirm = false
            privacy = .init()
        }
    }

    private func status(_ outcome: FriendRequestOutcome) -> String {
        switch outcome {
        case .accepted: String(localized: "微信已确认接受；联系人资料以同步结果为准。")
        case .needsReview, .submitting: String(localized: "接受结果待确认，不会自动重试。")
        case .rejected: String(localized: "微信未接受此次操作。")
        case .notSubmitted: String(localized: "未提交接受操作。")
        }
    }

    private func accept(_ frozen: PendingAcceptance) {
        guard mayReviewIncoming, connected, scene == .active, selection?.event == frozen.event,
              store.canAcceptFriend(frozen.event), !working else {
            note = String(localized: "申请已经变化，请刷新后重新查看。")
            return
        }
        let request = generation
        selection = nil
        working = true
        note = nil
        Task {
            guard request == generation, connected, scene == .active else { working = false; return }
            let result = await store.acceptFriend(frozen.event, privacy: frozen.privacy, using: workspace)
            working = false
            guard request == generation, connected, scene == .active else { return }
            if result == .notSubmitted && store.friendAcceptance(for: peer)?.matches(frozen.event) != true {
                note = String(localized: "未提交，可能是申请已变化或本机无法保存。")
            } else if result == .needsReview {
                note = status(result)
            }
        }
    }

    private func resetSelection() {
        generation = UUID()
        confirm = false
        selection = nil
        historyDeletion = nil
        confirmDeletion = false
        privacy = .init()
    }
}
