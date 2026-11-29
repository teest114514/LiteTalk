import ChatCore
import SwiftUI
import UIKit
import PhotosUI
import AVKit
import AVFoundation
import ImageIO
import QuickLook
import UniformTypeIdentifiers
import UserNotifications

@MainActor
struct ContactsDirectory: View {
    let store: DemoStore
    var workspace: NativeWorkspace? = nil
    @State private var query = ""
    @State private var category: ConversationCategory = .direct
    private let categories: [ConversationCategory] = [.group, .direct, .service, .official]

    private func title(for category: ConversationCategory) -> String {
        switch category {
        case .group: String(localized: "群聊")
        case .direct: String(localized: "联系人")
        case .service: String(localized: "服务号")
        case .official: String(localized: "公众号")
        }
    }

    private func prioritizeCategory() {
        if category == .service || category == .official {
            workspace?.prioritizeDirectoryBusinessTypes(in: store)
        }
    }

    private var visible: Bool { workspace.map { $0.phase == .connected && $0.inbox === store } ?? true }

    var body: some View {
        Group {
            if !visible {
                ContentUnavailableView(String(localized: "账户已断开"), systemImage: "lock", description: Text(String(localized: "重新连接后可查看通讯录。")))
            } else {
                let rows = store.categorizedDirectory(query)[category] ?? []
                List {
                    Section {
                        Picker("通讯录分类", selection: $category) {
                            ForEach(categories) { item in
                                Text(title(for: item)).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                    } footer: {
                        if category == .official {
                            Text("这里显示已识别的公众号和订阅类账号。")
                        }
                    }
                    if let workspace {
                        Section {
                            NavigationLink {
                                IncomingFriendsPanel(workspace: workspace, store: store)
                            } label: {
                                Label(String(localized: "新的朋友"), systemImage: "person.crop.circle.badge.plus")
                            }
                            NavigationLink {
                                FriendRequestPanel(workspace: workspace, store: store)
                            } label: {
                                Label(String(localized: "添加好友"), systemImage: "person.badge.plus")
                            }
                            NavigationLink {
                                GroupCreationPanel(store: store, workspace: workspace) { room in
                                    Conversation(chat: room, store: store, native: workspace)
                                }
                            } label: {
                                Label(String(localized: "新建群聊"), systemImage: "person.2.badge.plus")
                            }
                            Button {
                                Task { await workspace.refreshDirectory() }
                            } label: {
                                if store.directoryStatus == .loading {
                                    ProgressView(store.directoryStatus.title)
                                } else {
                                    Label(store.directoryStatus.title, systemImage: "arrow.clockwise")
                                }
                            }
                            .disabled(store.directoryStatus == .loading)
                        } footer: {
                            if workspace.updatingContactChanges {
                                Text(String(localized: "正在同步联系人变更。"))
                            } else if workspace.updatingDirectoryNames {
                                Text(String(localized: "正在补齐联系人与群聊名称。"))
                            } else if store.directoryStatus == .partial {
                                Text(String(localized: "已保存当前页，可以继续同步。"))
                            }
                        }
                    }
                    if rows.isEmpty {
                        ContentUnavailableView(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? String(localized: "此分类暂无记录") : String(localized: "没有匹配结果"),
                            systemImage: query.isEmpty ? "person.2" : "magnifyingglass")
                    } else {
                        section(title(for: category), rows)
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: String(localized: "搜索此分类的名称或账号"))
                .onAppear(perform: prioritizeCategory)
                .onChange(of: category) { _, _ in prioritizeCategory() }
            }
        }
        .navigationTitle(String(localized: "通讯录"))
    }

    @ViewBuilder
    private func section(_ title: String, _ rows: [Chat]) -> some View {
        if !rows.isEmpty {
            Section(title) {
                ForEach(rows) { chat in
                    NavigationLink {
                        DirectoryDetail(chat: chat, store: store, workspace: workspace)
                    } label: {
                        HStack(spacing: 11) {
                            Avatar(chat: chat, size: 36, store: store, workspace: workspace)
                            Text(store.currentTitle(chat)).lineLimit(2)
                        }
                    }
                    .onAppear { workspace?.prioritizeContactName(chat, in: store) }
                }
            }
        }
    }
}

@MainActor
struct DirectoryDetail: View {
    let chat: Chat
    let store: DemoStore
    var workspace: NativeWorkspace? = nil
    @State private var memberQuery = ""
    @State private var fetching = false
    @State private var failed = false

    private var visible: Bool { workspace.map { $0.phase == .connected && $0.inbox === store } ?? true }

    var body: some View {
        Group {
            if !visible {
                ContentUnavailableView(String(localized: "账户已断开"), systemImage: "lock", description: Text(String(localized: "重新连接后可查看资料。")))
            } else {
                List {
                    Section {
                        HStack(spacing: 13) {
                            Avatar(chat: chat, size: 58, store: store, workspace: workspace)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(store.currentTitle(chat)).font(.headline)
                                Text(chat.id)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 5)
                        NavigationLink {
                            Conversation(chat: chat, store: store, native: workspace)
                        } label: {
                            Label(chat.group && !store.canMessageIdentity(chat.id) ? String(localized: "查看聊天记录") : String(localized: "发消息"), systemImage: "bubble.left")
                        }
                        if store.canReadLocalThread(chat.id) {
                            NavigationLink {
                                ConversationMediaShelf(chat: chat, store: store, workspace: workspace) { thread, key in
                                    Conversation(chat: thread, store: store, native: workspace, initialSearchTarget: key)
                                }
                            } label: {
                                Label(String(localized: "聊天文件与媒体"), systemImage: "photo.on.rectangle")
                            }
                        }
                        if let workspace {
                            VoiceDialButton(workspace: workspace, store: store, chat: chat)
                        }
                        if let workspace, !chat.group, chat.id != workspace.account, ContactRemarkSnapshot.validPeer(chat.id) {
                            NavigationLink {
                                ContactRemarkPanel(peer: chat.id, store: store, workspace: workspace)
                            } label: {
                                Label(String(localized: "设置备注"), systemImage: "pencil.line")
                            }
                            NavigationLink {
                                ContactPrivacyPanel(chat: chat, store: store, workspace: workspace)
                            } label: {
                                Label(String(localized: "朋友权限"), systemImage: "hand.raised")
                            }
                            NavigationLink {
                                ContactRemovalPanel(chat: chat, store: store, workspace: workspace)
                            } label: {
                                Label(String(localized: "删除联系人"), systemImage: "person.crop.circle.badge.minus")
                                    .foregroundStyle(.red)
                            }
                        }
                        if let workspace, ThreadPreferences.validThread(chat.id), store.canMessageIdentity(chat.id) {
                            NavigationLink {
                                ThreadPreferencesPanel(chat: chat, store: store, workspace: workspace)
                            } label: { Label(String(localized: "聊天设置"), systemImage: "bell.badge") }
                        }
                        if let workspace, chat.group, GroupCreationDraft.validRoom(chat.id) {
                            NavigationLink {
                                GroupManagementPanel(chat: chat, store: store, workspace: workspace)
                            } label: { Label(String(localized: "群管理"), systemImage: "person.2.badge.gearshape") }
                        }
                        if let workspace, !chat.group || chat.id.hasSuffix("@chatroom") {
                            Button {
                                fetching = true
                                failed = false
                                Task {
                                    let ok = if chat.group { await workspace.refreshRoster(chat.id) }
                                        else { await workspace.refreshContact(chat.id) }
                                    fetching = false
                                    failed = !ok
                                }
                            } label: {
                                if fetching { ProgressView(String(localized: "正在更新")) }
                                else { Label(chat.group ? String(localized: "更新群成员") : String(localized: "更新联系人资料"), systemImage: "arrow.clockwise") }
                            }
                            .disabled(fetching)
                            if failed { Text(String(localized: "暂时无法更新，已保留原资料")).font(.footnote).foregroundStyle(.secondary) }
                        }
                    }
                    if chat.group {
                        if let roster = store.roster(for: chat.id) {
                            let rows = store.matchingGroupMembers(roster.members, query: memberQuery)
                            Section(roster.complete ? String(localized: "chat.roster.count", defaultValue: "群成员 · \(roster.members.count) 人") : String(localized: "群成员缓存（名单不完整）")) {
                                TextField(String(localized: "搜索群成员"), text: $memberQuery)
                                    .accessibilityLabel(String(localized: "搜索群成员"))
                                if rows.isEmpty { Text(String(localized: "未找到成员")).foregroundStyle(.secondary) }
                                ForEach(rows) { member in
                                    HStack {
                                        Avatar(chat: .init(id: member.id, title: member.displayName,
                                                           symbol: "person.fill", tint: 0, group: false),
                                               size: 28, store: store, workspace: workspace, room: chat.id)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(member.displayName).lineLimit(2)
                                            let details = store.memberSearchDetails(member)
                                            if !details.isEmpty {
                                                Text(verbatim: details.joined(separator: " · "))
                                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                            }
                                        }
                                        Spacer()
                                        if let role = member.role {
                                            Text(role.title).font(.caption.weight(.semibold))
                                                .padding(.horizontal, 7).padding(.vertical, 4)
                                                .background(Color.teal.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                            }
                        } else {
                            Section(String(localized: "群成员")) { Text(String(localized: "暂无可用成员资料")).foregroundStyle(.secondary) }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle(chat.group ? String(localized: "群聊详情") : String(localized: "联系人"))
        .navigationBarTitleDisplayMode(.inline)
    }
}


@MainActor
struct NewConversationPanel: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var query = ""
    @State private var limit = 48

    private var available: Bool {
        scene == .active && workspace.phase == .connected && workspace.inbox === store && store.hasOpenLiveInbox
    }

    var body: some View {
        Group {
            if available {
                List {
                    Section {
                        NavigationLink {
                            GroupCreationPanel(store: store, workspace: workspace) { chat in
                                Conversation(chat: chat, store: store, native: workspace)
                            }
                        } label: {
                            Label(String(localized: "新建群聊"), systemImage: "person.2.badge.plus")
                        }
                        NavigationLink {
                            FriendRequestPanel(workspace: workspace, store: store)
                        } label: {
                            Label(String(localized: "添加好友"), systemImage: "person.badge.plus")
                        }
                    }
                    Section(String(localized: "发起私聊")) {
                        let matches = store.newDirectChatCandidates(query)
                        if matches.isEmpty {
                            if PeerSearchQuery(query).isEmpty {
                                ContentUnavailableView(String(localized: "暂无可选联系人"), systemImage: "person.crop.circle",
                                                       description: Text(String(localized: "同步通讯录后即可选择联系人。")))
                                Button {
                                    guard available else { return }
                                    Task { await workspace.refreshDirectory() }
                                } label: {
                                    if store.directoryStatus == .loading { ProgressView(String(localized: "正在同步通讯录")) }
                                    else { Label(String(localized: "同步通讯录"), systemImage: "arrow.clockwise") }
                                }
                                .disabled(store.directoryStatus == .loading)
                            } else {
                                ContentUnavailableView(String(localized: "没有匹配联系人"), systemImage: "magnifyingglass",
                                                       description: Text(String(localized: "试试备注、昵称或账号标识。")))
                            }
                        }
                        ForEach(matches.prefix(limit)) { row in
                            NavigationLink {
                                if available, let chat = store.newDirectChat(row.id) {
                                    Conversation(chat: chat, store: store, native: workspace)
                                } else {
                                    ContentUnavailableView(String(localized: "联系人已不可打开"), systemImage: "lock")
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Avatar(chat: row, size: 38, store: store, workspace: workspace)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: row.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                        let details = store.pickerSecondaryNames(for: row)
                                        if row.title != row.id || !details.isEmpty {
                                            Text(verbatim: (details + [row.id]).joined(separator: " · "))
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                    }
                                }
                                .frame(minHeight: 44)
                            }
                        }
                        if matches.count > limit { Button(String(localized: "显示更多联系人")) { limit += 48 } }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: String(localized: "备注、昵称或账号"))
            } else {
                ContentUnavailableView(String(localized: "账户已断开"), systemImage: "lock",
                                       description: Text(String(localized: "重新连接当前账号后可新建聊天。")))
            }
        }
        .navigationTitle(String(localized: "新建聊天"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: query) { limit = 48 }
        .onChange(of: scene) { if scene == .background { query = ""; limit = 48 } }
    }
}
