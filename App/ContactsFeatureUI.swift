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

private enum DirectoryCategory: String, CaseIterable, Identifiable {
    case group, direct, wecom, service, official
    var id: Self { self }

    var title: String {
        switch self {
        case .group: AppLanguage.text("群聊")
        case .direct: AppLanguage.text("联系人")
        case .wecom: AppLanguage.text("企业微信")
        case .service: AppLanguage.text("服务号")
        case .official: AppLanguage.text("公众号")
        }
    }
}

@MainActor
struct ContactsDirectory: View {
    let store: DemoStore
    var workspace: NativeWorkspace? = nil
    @State private var query = ""
    @State private var category: DirectoryCategory = .direct
    private let categories: [DirectoryCategory] = [.group, .direct, .wecom, .service, .official]

    private func title(for category: DirectoryCategory) -> String { category.title }

    private func rowsForSelectedCategory() -> [Chat] {
        switch category {
        case .group:
            return store.categorizedDirectory(query)[.group] ?? []
        case .direct:
            return (store.categorizedDirectory(query)[.direct] ?? []).filter { row in
                !row.id.hasSuffix("@openim") && store.snapshot.directory?.contacts[row.id]?.isWeComContact != true
            }
        case .wecom:
            return store.wecomDirectory(query)
        case .service:
            return store.categorizedDirectory(query)[.service] ?? []
        case .official:
            return store.categorizedDirectory(query)[.official] ?? []
        }
    }

    private func prioritizeCategory() {
        if category == .service || category == .official {
            workspace?.prioritizeDirectoryBusinessTypes(in: store)
        } else if category == .wecom {
            Task { await workspace?.syncOpenIMContacts() }
        }
    }

    private var visible: Bool { workspace.map { $0.phase == .connected && $0.inbox === store } ?? true }

    var body: some View {
        Group {
            if !visible {
                ContentUnavailableView(AppLanguage.text("账户已断开"), systemImage: "lock", description: Text(AppLanguage.text("重新连接后可查看通讯录。")))
            } else {
                let rows = rowsForSelectedCategory()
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
                        } else if category == .wecom {
                            Text(AppLanguage.text("这里显示已添加的企业微信联系人（@openim）。"))
                        }
                    }
                    if let workspace {
                        Section {
                            NavigationLink {
                                IncomingFriendsPanel(workspace: workspace, store: store)
                            } label: {
                                Label(AppLanguage.text("新的朋友"), systemImage: "person.crop.circle.badge.plus")
                            }
                            NavigationLink {
                                FriendRequestPanel(workspace: workspace, store: store)
                            } label: {
                                Label(AppLanguage.text("添加好友"), systemImage: "person.badge.plus")
                            }
                            NavigationLink {
                                GroupCreationPanel(store: store, workspace: workspace) { room in
                                    Conversation(chat: room, store: store, native: workspace)
                                }
                            } label: {
                                Label(AppLanguage.text("新建群聊"), systemImage: "person.2.badge.plus")
                            }
                            NavigationLink {
                                ContactLabelsPanel(store: store, workspace: workspace)
                            } label: {
                                HStack {
                                    Label(AppLanguage.text("标签"), systemImage: "tag")
                                    Spacer()
                                    let labelCount = store.contactLabels().count
                                    if labelCount > 0 {
                                        Text("\(labelCount)")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Button {
                                Task {
                                    if category == .wecom {
                                        await workspace.syncOpenIMContacts(force: true)
                                    } else {
                                        await workspace.refreshDirectory()
                                    }
                                }
                            } label: {
                                if (category == .wecom && workspace.updatingOpenIMContacts) ||
                                   (category != .wecom && store.directoryStatus == .loading) {
                                    ProgressView(category == .wecom
                                        ? AppLanguage.text("正在同步企业微信联系人")
                                        : store.directoryStatus.title)
                                } else {
                                    Label(category == .wecom
                                        ? AppLanguage.text("同步企业微信联系人")
                                        : store.directoryStatus.title,
                                          systemImage: "arrow.clockwise")
                                }
                            }
                            .disabled((category == .wecom && workspace.updatingOpenIMContacts) ||
                                      (category != .wecom && store.directoryStatus == .loading))
                        } footer: {
                            if category == .wecom {
                                if workspace.updatingOpenIMContacts {
                                    Text(AppLanguage.text("正在同步企业微信联系人。"))
                                } else if let err = workspace.openIMSyncError {
                                    Text(AppLanguage.text("企业微信同步失败：") + err)
                                        .foregroundStyle(.red)
                                }
                            } else if workspace.updatingContactChanges {
                                Text(AppLanguage.text("正在同步联系人变更。"))
                            } else if workspace.updatingDirectoryNames {
                                Text(AppLanguage.text("正在补齐联系人与群聊名称。"))
                            } else if store.directoryStatus == .partial {
                                Text(AppLanguage.text("已保存当前页，可以继续同步。"))
                            }
                        }
                    }
                    if rows.isEmpty {
                        ContentUnavailableView(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? AppLanguage.text("此分类暂无记录") : AppLanguage.text("没有匹配结果"),
                            systemImage: query.isEmpty ? "person.2" : "magnifyingglass")
                    } else {
                        section(title(for: category), rows)
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: AppLanguage.text("搜索此分类的名称或账号"))
                .onAppear {
                    prioritizeCategory()
                    Task { await workspace?.syncOpenIMContacts() }
                }
                .onChange(of: category) { _, _ in prioritizeCategory() }
            }
        }
        .navigationTitle(AppLanguage.text("通讯录"))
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
                            if chat.id.hasSuffix("@openim") {
                                WeComBadge(corpName: store.snapshot.directory?.contacts[chat.id]?.corpName)
                            }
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
    @State private var privacyEnabled = false
    @State private var memberQuery = ""
    @State private var fetching = false
    @State private var failed = false
    @State private var pendingCall: (selection: VoiceDialSelection, video: Bool)?

    private var visible: Bool { workspace.map { $0.phase == .connected && $0.inbox === store } ?? true }

    var body: some View {
        Group {
            if !visible {
                ContentUnavailableView(AppLanguage.text("账户已断开"), systemImage: "lock", description: Text(AppLanguage.text("重新连接后可查看资料。")))
            } else {
                let profile = store.snapshot.directory?.contacts[chat.id]
                let contactLabels = store.labels(forContact: chat.id)
                let isOrdinaryPeer = !chat.group && workspace.map { chat.id != $0.account } ?? false && ContactRemarkSnapshot.validPeer(chat.id)
                let mutualGroups = chat.group ? [] : store.mutualGroups(with: chat.id)

                List {
                    Section {
                        HStack(alignment: .top, spacing: 14) {
                            Avatar(chat: chat, size: 64, store: store, workspace: workspace)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(store.currentTitle(chat)).font(.headline)
                                    if !chat.group, let sex = profile?.sex, sex == 1 || sex == 2 {
                                        Image(systemName: "person.fill")
                                            .font(.subheadline)
                                            .foregroundStyle(sex == 1 ? Color.blue : Color.pink)
                                            .accessibilityLabel(sex == 1 ? AppLanguage.text("男") : AppLanguage.text("女"))
                                    }
                                }
                                if chat.id.hasSuffix("@openim") {
                                    Text("@\(profile?.corpName ?? AppLanguage.text("企业微信"))")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.orange)
                                }
                                if !chat.group, let nick = profile?.nickname, !nick.isEmpty,
                                   (chat.id.hasSuffix("@openim") || nick != store.currentTitle(chat)) {
                                    Text("昵称: \(nick)")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                if let alias = profile?.alias, !alias.isEmpty {
                                    Text("微信号: \(alias)")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                } else if !chat.id.hasSuffix("@openim") {
                                    Text(chat.id)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                if !chat.group, let region = profile?.regionText {
                                    Text("地区: \(region)")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }

                    if chat.group {
                        Section {
                            NavigationLink {
                                Conversation(chat: chat, store: store, native: workspace)
                            } label: {
                                Label(!store.canMessageIdentity(chat.id) ? AppLanguage.text("查看聊天记录") :
                                      AppLanguage.text("发消息"), systemImage: "bubble.left")
                            }
                            if store.canReadLocalThread(chat.id) {
                                NavigationLink {
                                    ConversationMediaShelf(chat: chat, store: store, workspace: workspace) { thread, key in
                                        Conversation(chat: thread, store: store, native: workspace, initialSearchTarget: key)
                                    }
                                } label: {
                                    Label(AppLanguage.text("聊天文件与媒体"), systemImage: "photo.on.rectangle")
                                }
                            }
                            if let workspace {
                                VoiceDialButton(workspace: workspace, store: store, chat: chat)
                            }
                            if let workspace, ThreadPreferences.validThread(chat.id), store.canMessageIdentity(chat.id) {
                                NavigationLink {
                                    ThreadPreferencesPanel(chat: chat, store: store, workspace: workspace)
                                } label: { Label(AppLanguage.text("聊天设置"), systemImage: "bell.badge") }
                            }
                            if let workspace, GroupCreationDraft.validRoom(chat.id) {
                                NavigationLink {
                                    GroupManagementPanel(chat: chat, store: store, workspace: workspace)
                                } label: { Label(AppLanguage.text("群管理"), systemImage: "person.2.badge.gearshape") }
                            }
                            if let workspace, chat.id.hasSuffix("@chatroom") {
                                Button {
                                    fetching = true
                                    failed = false
                                    Task {
                                        let ok = await workspace.refreshRoster(chat.id)
                                        fetching = false
                                        failed = !ok
                                    }
                                } label: {
                                    if fetching { ProgressView(AppLanguage.text("正在更新")) }
                                    else { Label(AppLanguage.text("更新群成员"), systemImage: "arrow.clockwise") }
                                }
                                .disabled(fetching)
                                if failed { Text(AppLanguage.text("暂时无法更新，已保留原资料")).font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                    } else {
                        if chat.id.hasSuffix("@openim") {
                            let hasRemark = (profile?.remark?.isEmpty == false)
                            if hasRemark || !contactLabels.isEmpty {
                                Section(AppLanguage.text("朋友资料")) {
                                    if let remark = profile?.remark, !remark.isEmpty {
                                        LabeledContent(AppLanguage.text("备注")) {
                                            Text(remark)
                                        }
                                    }
                                    if !contactLabels.isEmpty {
                                        LabeledContent(AppLanguage.text("标签")) {
                                            Text(contactLabels.map(\.name).joined(separator: "、"))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            Section(AppLanguage.text("企业信息")) {
                                LabeledContent(AppLanguage.text("来自")) {
                                    HStack(spacing: 5) {
                                        Text(AppLanguage.text("企业微信"))
                                        Image(systemName: "bubble.left.and.text.bubble.right.fill")
                                            .font(.footnote)
                                            .foregroundStyle(.blue)
                                    }
                                }
                                if let corp = profile?.corpName, !corp.isEmpty {
                                    LabeledContent(AppLanguage.text("企业")) {
                                        HStack(spacing: 5) {
                                            Text(corp)
                                            Image(systemName: "checkmark.shield.fill")
                                                .font(.footnote)
                                                .foregroundStyle(.green)
                                        }
                                    }
                                }
                                if let fields = profile?.customInfo {
                                    ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                                        LabeledContent(field.title) {
                                            HStack(spacing: 5) {
                                                Text(field.value).textSelection(.enabled)
                                                if field.title.contains("实名") || field.title.localizedCaseInsensitiveContains("real name") {
                                                    Image(systemName: "person.text.rectangle.fill")
                                                        .font(.footnote)
                                                        .foregroundStyle(.blue)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        if let workspace, isOrdinaryPeer {
                            Section(AppLanguage.text("朋友资料")) {
                                NavigationLink {
                                    ContactRemarkPanel(peer: chat.id, store: store, workspace: workspace)
                                } label: {
                                    LabeledContent(AppLanguage.text("备注")) {
                                        Text(profile?.remark ?? AppLanguage.text("添加备注名"))
                                            .foregroundStyle(profile?.remark == nil ? .secondary : .primary)
                                    }
                                }
                                NavigationLink {
                                    ContactLabelsPanel(store: store, workspace: workspace)
                                } label: {
                                    LabeledContent(AppLanguage.text("标签")) {
                                        Text(contactLabels.isEmpty ? AppLanguage.text("未设置") : contactLabels.map(\.name).joined(separator: "、"))
                                            .foregroundStyle(contactLabels.isEmpty ? .secondary : .primary)
                                            .lineLimit(2)
                                    }
                                }
                                NavigationLink {
                                    ContactPrivacyPanel(chat: chat, store: store, workspace: workspace)
                                } label: {
                                    LabeledContent(AppLanguage.text("朋友权限")) {
                                        Text(profile?.friendPrivacySummary ?? "")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        } else if !chat.id.hasSuffix("@openim"), !contactLabels.isEmpty {
                            Section(AppLanguage.text("朋友资料")) {
                                LabeledContent(AppLanguage.text("标签")) {
                                    Text(contactLabels.map(\.name).joined(separator: "、"))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        if let workspace, isOrdinaryPeer, !chat.id.contains("@"), profile?.businessKind == nil {
                            Section {
                                NavigationLink {
                                    UserMomentsPanel(workspace: workspace, username: chat.id, displayTitle: store.currentTitle(chat))
                                } label: {
                                    Label(AppLanguage.text("朋友圈"), systemImage: "photo.on.rectangle.angled")
                                }
                            }
                        }

                        if isOrdinaryPeer || !mutualGroups.isEmpty || profile?.signature != nil || profile?.sourceDescription != nil || profile?.contactCreateTimeText != nil {
                            Section(AppLanguage.text("更多信息")) {
                                if isOrdinaryPeer || !mutualGroups.isEmpty {
                                    NavigationLink {
                                        MutualGroupsPanel(peerName: store.currentTitle(chat), groups: mutualGroups, store: store, workspace: workspace)
                                    } label: {
                                        LabeledContent(AppLanguage.text("共同群聊"), value: "\(mutualGroups.count)个")
                                    }
                                }
                                if let signature = profile?.signature, !signature.isEmpty {
                                    LabeledContent(AppLanguage.text("个性签名")) {
                                        Text(signature).textSelection(.enabled)
                                    }
                                }
                                if let source = profile?.sourceDescription {
                                    LabeledContent(AppLanguage.text("来源"), value: source)
                                }
                                if let addedDate = profile?.contactCreateTimeText {
                                    LabeledContent(AppLanguage.text("添加时间"), value: addedDate)
                                }
                            }
                        }

                        Section {
                            let dialTarget = workspace?.voiceDialSelection(for: chat, in: store)
                            HStack(spacing: 0) {
                                NavigationLink {
                                    Conversation(chat: chat, store: store, native: workspace)
                                } label: {
                                    VStack(spacing: 6) {
                                        Image(systemName: privacyEnabled ? "lock.bubble" : "bubble.left")
                                            .font(.title3)
                                        Text(privacyEnabled ? AppLanguage.text("私密会话") : AppLanguage.text("发消息"))
                                            .font(.footnote.weight(.medium))
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.accentColor)

                                if let dialTarget {
                                    Divider().frame(height: 32)
                                    Button {
                                        pendingCall = (dialTarget, false)
                                    } label: {
                                        VStack(spacing: 6) {
                                            Image(systemName: "phone")
                                                .font(.title3)
                                            Text(AppLanguage.text("语音聊天"))
                                                .font(.footnote.weight(.medium))
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Color.accentColor)

                                    Divider().frame(height: 32)
                                    Button {
                                        pendingCall = (dialTarget, true)
                                    } label: {
                                        VStack(spacing: 6) {
                                            Image(systemName: "video")
                                                .font(.title3)
                                            Text(AppLanguage.text("视频聊天"))
                                                .font(.footnote.weight(.medium))
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Color.accentColor)
                                }
                            }
                        }

                        Section {
                            if let workspace, store.isCachedOrdinaryContact(chat.id) {
                                let thread = PrivateThread(account: workspace.account, peer: chat.id)
                                Picker("会话模式", selection: Binding(get: { privacyEnabled }, set: {
                                    thread.setEnabled($0)
                                    privacyEnabled = $0
                                })) {
                                    Text("普通").tag(false)
                                    Text("隐私").tag(true)
                                }
                                .pickerStyle(.segmented)
                                .onAppear { privacyEnabled = thread.enabled }
                            }
                            if store.canReadLocalThread(chat.id) {
                                NavigationLink {
                                    ConversationMediaShelf(chat: chat, store: store, workspace: workspace) { thread, key in
                                        Conversation(chat: thread, store: store, native: workspace, initialSearchTarget: key)
                                    }
                                } label: {
                                    Label(AppLanguage.text("聊天文件与媒体"), systemImage: "photo.on.rectangle")
                                }
                            }
                            if let workspace, ThreadPreferences.validThread(chat.id), store.canMessageIdentity(chat.id) {
                                NavigationLink {
                                    ThreadPreferencesPanel(chat: chat, store: store, workspace: workspace)
                                } label: { Label(AppLanguage.text("聊天设置"), systemImage: "bell.badge") }
                            }
                            if let workspace {
                                Button {
                                    fetching = true
                                    failed = false
                                    Task {
                                        let ok = await workspace.refreshContact(chat.id)
                                        fetching = false
                                        failed = !ok
                                    }
                                } label: {
                                    if fetching { ProgressView(AppLanguage.text("正在更新")) }
                                    else { Label(AppLanguage.text("更新联系人资料"), systemImage: "arrow.clockwise") }
                                }
                                .disabled(fetching)
                                if failed { Text(AppLanguage.text("暂时无法更新，已保留原资料")).font(.footnote).foregroundStyle(.secondary) }
                            }
                            if let workspace, isOrdinaryPeer {
                                NavigationLink {
                                    ContactRemovalPanel(chat: chat, store: store, workspace: workspace)
                                } label: {
                                    Label(AppLanguage.text("删除联系人"), systemImage: "person.crop.circle.badge.minus")
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                    if chat.group {
                        if let roster = store.roster(for: chat.id) {
                            let rows = store.matchingGroupMembers(roster.members, query: memberQuery)
                            Section(roster.complete ? AppLanguage.text("chat.roster.count", defaultValue: "群成员 · \(roster.members.count) 人") : AppLanguage.text("群成员缓存（名单不完整）")) {
                                TextField(AppLanguage.text("搜索群成员"), text: $memberQuery)
                                    .accessibilityLabel(AppLanguage.text("搜索群成员"))
                                if rows.isEmpty { Text(AppLanguage.text("未找到成员")).foregroundStyle(.secondary) }
                                ForEach(rows) { member in
                                    let memberRow = HStack {
                                        Avatar(chat: .init(id: member.id, title: member.displayName,
                                                           symbol: "person.fill", tint: 0, group: false),
                                               size: 28, store: store, workspace: workspace, room: chat.id)
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 5) {
                                                Text(member.displayName).lineLimit(2)
                                                if member.id.hasSuffix("@openim") {
                                                    WeComBadge(corpName: store.snapshot.directory?.contacts[member.id]?.corpName)
                                                }
                                            }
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
                                    if let peer = store.profileForMember(member.id, in: chat.id) {
                                        NavigationLink { DirectoryDetail(chat: peer, store: store, workspace: workspace) }
                                            label: { memberRow }
                                    } else { memberRow }
                                }
                            }
                        } else {
                            Section(AppLanguage.text("群成员")) { Text(AppLanguage.text("暂无可用成员资料")).foregroundStyle(.secondary) }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .confirmationDialog(
                    pendingCall?.video == true ? AppLanguage.text("发起视频通话？") : AppLanguage.text("发起语音通话？"),
                    isPresented: Binding(get: { pendingCall != nil }, set: { if !$0 { pendingCall = nil } }),
                    titleVisibility: .visible
                ) {
                    if let call = pendingCall, let workspace {
                        Button(call.video ? AppLanguage.text("视频通话") : AppLanguage.text("语音通话")) {
                            pendingCall = nil
                            workspace.dialVoice(call.selection, for: chat, in: store, video: call.video)
                        }
                    }
                    Button(AppLanguage.text("取消"), role: .cancel) { pendingCall = nil }
                } message: {
                    if let call = pendingCall {
                        Text(AppLanguage.text("call.dial.confirm", defaultValue: "呼叫\(call.selection.name)（\(call.selection.peer)）。麦克风和本机镜头默认关闭。"))
                    }
                }
                .task(id: chat.id) {
                    guard let workspace, !chat.group else { return }
                    let current = store.snapshot.directory?.contacts[chat.id]
                    let needsRefresh = chat.id.hasSuffix("@openim")
                        ? (current?.corpName == nil || current?.customInfo == nil)
                        : (current?.source == nil || current?.contactCreateTime == nil || (current?.sex == nil && current?.province == nil && current?.signature == nil && current?.friendPrivacy == nil))
                    if needsRefresh {
                        _ = await workspace.refreshContact(chat.id)
                    }
                }
            }
        }
        .navigationTitle(chat.group ? AppLanguage.text("群聊详情") : AppLanguage.text("联系人"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct MutualGroupsPanel: View {
    let peerName: String
    let groups: [Chat]
    let store: DemoStore
    var workspace: NativeWorkspace? = nil

    var body: some View {
        List {
            if groups.isEmpty {
                ContentUnavailableView(
                    AppLanguage.text("暂无共同群聊"),
                    systemImage: "person.2",
                    description: Text(AppLanguage.text("打开群聊或更新群成员后，会自动统计共同群聊。"))
                )
            } else {
                Section(AppLanguage.text("共 \(groups.count) 个群聊")) {
                    ForEach(groups) { group in
                        NavigationLink {
                            Conversation(chat: group, store: store, native: workspace)
                        } label: {
                            HStack(spacing: 11) {
                                Avatar(chat: group, size: 36, store: store, workspace: workspace)
                                Text(store.currentTitle(group)).lineLimit(2)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(AppLanguage.text("共同群聊"))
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
                            Label(AppLanguage.text("新建群聊"), systemImage: "person.2.badge.plus")
                        }
                        NavigationLink {
                            FriendRequestPanel(workspace: workspace, store: store)
                        } label: {
                            Label(AppLanguage.text("添加好友"), systemImage: "person.badge.plus")
                        }
                    }
                    Section(AppLanguage.text("发起私聊")) {
                        let matches = store.newDirectChatCandidates(query)
                        if matches.isEmpty {
                            if PeerSearchQuery(query).isEmpty {
                                ContentUnavailableView(AppLanguage.text("暂无可选联系人"), systemImage: "person.crop.circle",
                                                       description: Text(AppLanguage.text("同步通讯录后即可选择联系人。")))
                                Button {
                                    guard available else { return }
                                    Task { await workspace.refreshDirectory() }
                                } label: {
                                    if store.directoryStatus == .loading { ProgressView(AppLanguage.text("正在同步通讯录")) }
                                    else { Label(AppLanguage.text("同步通讯录"), systemImage: "arrow.clockwise") }
                                }
                                .disabled(store.directoryStatus == .loading)
                            } else {
                                ContentUnavailableView(AppLanguage.text("没有匹配联系人"), systemImage: "magnifyingglass",
                                                       description: Text(AppLanguage.text("试试备注、昵称或账号标识。")))
                            }
                        }
                        ForEach(matches.prefix(limit)) { row in
                            NavigationLink {
                                if available, let chat = store.newDirectChat(row.id) {
                                    Conversation(chat: chat, store: store, native: workspace)
                                } else {
                                    ContentUnavailableView(AppLanguage.text("联系人已不可打开"), systemImage: "lock")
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
                        if matches.count > limit { Button(AppLanguage.text("显示更多联系人")) { limit += 48 } }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: AppLanguage.text("备注、昵称或账号"))
            } else {
                ContentUnavailableView(AppLanguage.text("账户已断开"), systemImage: "lock",
                                       description: Text(AppLanguage.text("重新连接当前账号后可新建聊天。")))
            }
        }
        .navigationTitle(AppLanguage.text("新建聊天"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: query) { limit = 48 }
        .onChange(of: scene) { if scene == .background { query = ""; limit = 48 } }
    }
}

@MainActor
struct ContactLabelsPanel: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var query = ""
    @State private var refreshing = false
    @State private var statusMessage: String?

    private var visible: Bool { workspace.phase == .connected && workspace.appInForeground && workspace.inbox === store }
    private var filteredLabels: [ContactLabel] {
        let all = store.contactLabels()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter { $0.name.localizedStandardContains(trimmed) }
    }

    var body: some View {
        Group {
            if !visible {
                ContentUnavailableView(AppLanguage.text("账户已断开"), systemImage: "lock",
                                       description: Text(AppLanguage.text("重新连接后可查看联系人标签。")))
            } else {
                List {
                    if let statusMessage {
                        Section {
                            Text(verbatim: statusMessage).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if filteredLabels.isEmpty {
                        ContentUnavailableView(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "暂无联系人标签" : "没有匹配的标签",
                            systemImage: "tag",
                            description: Text("点击右上角刷新，从微信同步标签和联系人标签映射。"))
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                Task { await reloadLabels(forceContacts: true) }
                            } label: {
                                if refreshing { ProgressView("正在同步标签…") }
                                else { Label("同步标签", systemImage: "arrow.clockwise") }
                            }
                            .disabled(refreshing)
                        }
                    } else {
                        Section("所有标签（\(filteredLabels.count)）") {
                            ForEach(filteredLabels) { label in
                                let members = store.contacts(inLabel: label.id)
                                NavigationLink {
                                    ContactLabelMembersPanel(label: label, store: store, workspace: workspace)
                                } label: {
                                    HStack {
                                        Label(label.name, systemImage: "tag")
                                        Spacer()
                                        Text("\(members.count) 人")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        let pending = store.pendingContactLabelPeers().count
                        if pending > 0 {
                            Section {
                                if refreshing {
                                    ProgressView("正在同步联系人标签归属（剩余 \(pending) 位）…")
                                } else {
                                    Button("补全其余联系人标签归属（\(pending) 位）") {
                                        Task { await reloadLabels(forceContacts: true) }
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: "搜索标签名称")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await reloadLabels(forceContacts: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(refreshing || scene != .active)
                        .accessibilityLabel("刷新标签")
                    }
                }
                .refreshable {
                    await reloadLabels(forceContacts: true)
                }
                .task(id: workspace.lease) {
                    if store.contactLabels().isEmpty || !store.pendingContactLabelPeers().isEmpty {
                        await reloadLabels(forceContacts: !store.pendingContactLabelPeers().isEmpty)
                    }
                }
            }
        }
        .navigationTitle("标签")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func reloadLabels(forceContacts: Bool) async {
        guard !refreshing, visible else { return }
        refreshing = true
        statusMessage = nil
        defer { refreshing = false }
        let ok = await workspace.refreshContactLabels()
        if !ok {
            statusMessage = "暂时未能刷新标签列表，已保留本机缓存。"
        }
        if forceContacts {
            await workspace.refreshMissingContactLabels(in: store)
        }
    }
}

@MainActor
private struct ContactLabelMembersPanel: View {
    let label: ContactLabel
    let store: DemoStore
    let workspace: NativeWorkspace
    @State private var query = ""

    var body: some View {
        let members = store.contacts(inLabel: label.id, query: query)
        List {
            if members.isEmpty {
                ContentUnavailableView(
                    query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "此标签下暂无联系人" : "没有匹配联系人",
                    systemImage: "person.2",
                    description: Text("若该标签最近调整过成员，可返回上一页下拉刷新同步。")
                )
            } else {
                Section("\(label.name) · \(members.count) 人") {
                    ForEach(members) { chat in
                        NavigationLink {
                            DirectoryDetail(chat: chat, store: store, workspace: workspace)
                        } label: {
                            HStack(spacing: 11) {
                                Avatar(chat: chat, size: 36, store: store, workspace: workspace)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store.currentTitle(chat)).lineLimit(2)
                                    let details = store.pickerSecondaryNames(for: chat)
                                    if !details.isEmpty {
                                        Text(verbatim: details.joined(separator: " · "))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: "搜索标签内联系人")
        .navigationTitle(label.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
