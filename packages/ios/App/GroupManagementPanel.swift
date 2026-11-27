import SwiftUI

@MainActor
struct GroupManagementPanel: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace

    @Environment(\.scenePhase) private var scene
    @State private var snapshot: GroupManagementSnapshot?
    @State private var editing: GroupChangeKind?
    @State private var busy = false
    @State private var notice: String?
    @State private var announcementExpanded = false

    private var available: Bool { workspace.phase == .connected && workspace.inbox === store }
    private var left: Bool { store.isGroupDeparted(chat.id) }
    private var pending: GroupEditAttempt? { store.pendingGroupEdit(chat.id) }
    private var canEdit: Bool { available && scene == .active && !busy && !left && pending == nil && snapshot != nil }
    private var announcementNeedsRefresh: Bool { store.groupAnnouncementNeedsRefresh(chat.id) }
    private var announcement: String? {
        guard scene == .active, !announcementNeedsRefresh else { return nil }
        if let detail = store.groupAnnouncement(chat.id) { return detail.text }
        return snapshot?.announcementDetail == nil ? snapshot?.announcement : nil
    }
    private var canClearAnnouncement: Bool {
        guard let snapshot else { return false }
        return snapshot.canRemove && snapshot.announcement?.isEmpty == false &&
            store.canClearGroupAnnouncement(from: snapshot)
    }

    var body: some View {
        Group {
            if available {
                List {
                    Section {
                        HStack(spacing: 14) {
                            Image(systemName: "person.2.fill")
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: 50, height: 50)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(snapshot?.title ?? store.currentTitle(chat)).font(.headline)
                                Text(left ? String(localized: "已退出群聊") : (snapshot.map { String(localized: "group.members.count", defaultValue: "\($0.roster.members.count) 位群成员") } ?? String(localized: "尚未核对群资料")))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                        Button {
                            Task { await load() }
                        } label: {
                            if busy { ProgressView("正在核对群资料…") }
                            else { Label(left ? String(localized: "核对入群状态") : (pending == nil ? String(localized: "更新群资料") : String(localized: "核对更改结果")), systemImage: "arrow.clockwise") }
                        }
                        .disabled(busy || scene != .active)
                    }
                    if let pending {
                        Section(String(localized: "group.change.pending", defaultValue: "待核对 · \(pending.change.kind.title)")) {
                            if let name = pending.change.name { LabeledContent(String(localized: "新名称"), value: name.isEmpty ? String(localized: "未设置") : name) }
                            ForEach(pending.change.members, id: \.self) { Text($0).font(.subheadline) }
                            Text("更新群资料只会读取实际状态，不会再次提交。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let notice {
                        Section {
                            Label(notice, systemImage: "info.circle").foregroundStyle(.secondary)
                        }
                    }
                    if !left {
                        Section("群公告") {
                            if let announcement {
                                if announcement.isEmpty { Text("暂无公告").foregroundStyle(.secondary) }
                                else {
                                    DisclosureGroup(isExpanded: $announcementExpanded) {
                                        Text(verbatim: announcement).textSelection(.enabled)
                                            .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.top, 6)
                                    } label: {
                                        if announcementExpanded { Text("完整公告") }
                                        else { Text(verbatim: announcement).lineLimit(3) }
                                    }
                                }
                                if !announcement.isEmpty, let time = store.groupAnnouncement(chat.id)?.publishedAt, time > 0 {
                                    Text(Date(timeIntervalSince1970: Double(time)), format: .dateTime.year().month().day().hour().minute())
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            } else if announcementNeedsRefresh {
                                Text("公告有更新，等待核对。也可点「更新群资料」。").foregroundStyle(.secondary)
                            } else {
                                Text("尚未读取公告").foregroundStyle(.secondary)
                            }
                            if canClearAnnouncement { editButton(.clearAnnouncement) }
                        }
                        Section("群设置") {
                            editButton(.rename)
                            editButton(.myName)
                            editButton(.add)
                            editButton(.remove)
                        }
                        Section {
                            editButton(.leave)
                        } footer: {
                            Text("退出后仍可查看本机已保存的聊天记录。")
                        }
                    }
                }
                .listStyle(.insetGrouped)
            } else {
                ContentUnavailableView("账户已断开", systemImage: "lock",
                                       description: Text("重新连接后可核对群资料。"))
            }
        }
        .navigationTitle("群管理")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .sheet(item: $editing) { kind in
            if let snapshot, kind != .clearAnnouncement || canClearAnnouncement {
                GroupEditSheet(kind: kind, snapshot: snapshot, store: store, own: workspace.account) { change in
                    submit(change, from: snapshot)
                }
            }
        }
        .onChange(of: scene) { _, phase in
            if phase != .active { editing = nil; snapshot = nil; workspace.forgetGroupManagementSelection() }
        }
        .onChange(of: canClearAnnouncement) { _, current in
            if !current && editing == .clearAnnouncement { editing = nil }
        }
        .onChange(of: available) { _, connected in
            if !connected { editing = nil; snapshot = nil }
        }
        .onDisappear { workspace.forgetGroupManagementSelection() }
    }

    private func editButton(_ kind: GroupChangeKind) -> some View {
        Button(role: kind.destructive ? .destructive : nil) {
            editing = kind
        } label: {
            if kind == .myName {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(kind.title)
                        Text(snapshot?.myName.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "可为本群单独设置"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } icon: { Image(systemName: kind.symbol) }
            } else { Label(kind.title, systemImage: kind.symbol) }
        }
            .disabled(!canEdit || (kind == .remove && snapshot?.canRemove != true))
    }

    private func load() async {
        guard !Task.isCancelled, available, scene == .active, !busy else { return }
        let wasPending = pending != nil
        busy = true
        defer { busy = false }
        snapshot = nil
        announcementExpanded = false
        notice = nil
        do {
            let latest = try await workspace.loadGroupManagement(chat.id)
            guard available, scene == .active, !Task.isCancelled else { return }
            snapshot = latest
            if wasPending && pending == nil { notice = left ? String(localized: "微信已确认退出群聊。") : GroupEditStatus.confirmed.title }
        } catch {
            if available && scene == .active && !Task.isCancelled { notice = String(localized: "暂时无法核对完整群资料。") }
        }
    }

    private func submit(_ change: GroupChange, from baseline: GroupManagementSnapshot) {
        guard canEdit, snapshot == baseline, baseline.permits(change, own: workspace.account),
              change.kind != .clearAnnouncement || canClearAnnouncement else { return }
        editing = nil
        busy = true
        notice = nil
        Task { @MainActor in
            defer { busy = false }
            guard available, scene == .active, snapshot == baseline else { return }
            let result = await store.editGroup(change, from: baseline, using: workspace)
            guard available, scene == .active else { return }
            snapshot = result.observed
            notice = left ? String(localized: "微信已确认退出群聊。") : result.status.title
        }
    }
}

@MainActor
private struct GroupEditSheet: View {
    let kind: GroupChangeKind
    let snapshot: GroupManagementSnapshot
    let store: DemoStore
    let own: String
    let submit: (GroupChange) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var name = ""
    @State private var search = ""
    @State private var checked: Set<String> = []
    @State private var reviewing = false

    private var change: GroupChange {
        .init(kind, room: snapshot.room, name: kind.editsText ? name : nil, members: Array(checked))
    }
    private var valid: Bool {
        scene == .active && snapshot.permits(change, own: own) &&
            (kind != .add || checked.allSatisfy(store.canMessageIdentity))
    }

    private var showingReview: Bool { reviewing || (!kind.editsText && !kind.picksMembers) }
    private var confirmTitle: String {
        switch kind {
        case .leave: String(localized: "确认退出")
        case .clearAnnouncement: String(localized: "确认清空")
        case .remove: String(localized: "确认移除")
        default: String(localized: "确认提交")
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if showingReview {
                    List {
                        Section {
                            LabeledContent(String(localized: "群聊"), value: snapshot.title ?? snapshot.room)
                            if let title = change.name {
                                LabeledContent(kind == .myName ? String(localized: "新群昵称") : String(localized: "新群名称"), value: title.isEmpty ? String(localized: "清除群昵称") : title)
                            }
                        }
                        if kind.picksMembers {
                            Section {
                                ForEach(reviewRows) { LabelledMember(row: $0, selected: nil) }
                            } header: {
                                Text(kind == .add
                                     ? String(localized: "group.members.add", defaultValue: "即将添加 · \(checked.count) 位")
                                     : String(localized: "group.members.remove", defaultValue: "即将移除 · \(checked.count) 位"))
                            } footer: {
                                Text(kind == .add ? String(localized: "是否成功加入，以微信返回的群名单为准。") : String(localized: "移除后，对方不能再参与这个群聊。"))
                            }
                        } else if kind == .clearAnnouncement, let current = snapshot.announcement {
                            Section {
                                Text(verbatim: current).textSelection(.enabled)
                            } header: {
                                Text("将清空以下公告")
                            } footer: {
                                Text("清空后，群成员将无法再从群资料中查看这条公告。")
                            }
                        } else if kind == .leave {
                            Section {
                                Label("退出后无法在该群发送消息", systemImage: "rectangle.portrait.and.arrow.right")
                                Text("这不会删除本机已保存的聊天记录。").foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if kind.editsText {
                    Form {
                        Section {
                            TextField(kind == .rename ? String(localized: "输入新群名称") : String(localized: "输入我在本群的昵称"), text: $name)
                                .textInputAutocapitalization(.never)
                            if kind == .myName, !name.isEmpty {
                                Button(String(localized: "清除群昵称")) { name = "" }
                            }
                        } header: {
                            Text(kind == .rename ? String(localized: "群名称") : String(localized: "群内昵称"))
                        } footer: {
                            if name.utf8.count > 512 { Text("名称过长。") }
                            else { Text(kind == .rename ? String(localized: "群成员会看到更新后的群名称。") : String(localized: "仅对此群生效，留空可清除自定义昵称。")) }
                        }
                    }
                } else {
                    List {
                        Section {
                            let query = PeerSearchQuery(search)
                            let visible = rows.filter { query.matches([$0.name, $0.id] + $0.details) }
                            if visible.isEmpty {
                                ContentUnavailableView("没有可选成员", systemImage: "person.2",
                                                       description: Text(kind == .add ? String(localized: "可在通讯录同步更多联系人。") : String(localized: "没有符合条件的成员。")))
                            }
                            ForEach(visible) { row in
                                Button {
                                    if !checked.insert(row.id).inserted { checked.remove(row.id) }
                                } label: { LabelledMember(row: row, selected: checked.contains(row.id)) }
                                    .buttonStyle(.plain)
                                    .disabled(!checked.contains(row.id) && checked.count >= 40)
                                    .accessibilityAddTraits(checked.contains(row.id) ? .isSelected : [])
                            }
                        } header: {
                            HStack {
                                Text(String(localized: "group.members.picked", defaultValue: "已选 \(checked.count)/40"))
                                Spacer()
                                if !checked.isEmpty { Button("清空") { checked.removeAll() } }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .searchable(text: $search, prompt: "搜索名称或账号")
                }
            }
            .navigationTitle(showingReview && (kind.editsText || kind.picksMembers) ? String(localized: "核对更改") : kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(reviewing ? String(localized: "返回") : String(localized: "取消")) {
                        if reviewing { reviewing = false } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if showingReview {
                        Button(confirmTitle, role: kind.destructive ? .destructive : nil) {
                            guard valid else { return }
                            submit(change)
                        }
                        .disabled(!valid)
                    } else {
                        Button(String(localized: "下一步")) { reviewing = true }.disabled(!valid)
                    }
                }
            }
        }
        .onAppear {
            if kind == .rename { name = snapshot.title ?? "" }
            if kind == .myName { name = snapshot.myName ?? "" }
        }
    }

    private struct Choice: Identifiable {
        let id: String
        let name: String
        var details: [String] = []
    }

    private struct LabelledMember: View {
        let row: Choice
        let selected: Bool?

        var body: some View {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.fill").font(.title2).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name).foregroundStyle(.primary)
                    if !row.details.isEmpty {
                        Text(verbatim: row.details.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if row.id != row.name { Text(row.id).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                if let selected {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
    }

    private var rows: [Choice] {
        if kind == .add {
            let current = Set(snapshot.roster.members.map(\.id))
            return store.groupCreationCandidates().filter { !current.contains($0.id) }
                .map { .init(id: $0.id, name: $0.title, details: store.pickerSecondaryNames(for: $0)) }
        }
        let owner = snapshot.roster.members.first { $0.id == own }?.role == .owner
        let presentation = snapshot.roster.projectingNames(onto: store.roster(for: snapshot.room))?.members ?? []
        let labels = Dictionary(uniqueKeysWithValues: presentation.map { ($0.id, $0) })
        return snapshot.roster.members.filter {
            snapshot.canRemove && (owner || $0.role == nil) &&
                GroupChange(.remove, room: snapshot.room, members: [$0.id]).isValid(own: own)
        }.map { observed in
            let display = labels[observed.id] ?? observed
            return Choice(id: observed.id, name: display.displayName, details: store.memberSearchDetails(display))
        }
            .sorted {
                let comparison = $0.name.localizedStandardCompare($1.name)
                return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
            }
    }

    private var reviewRows: [Choice] {
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        return checked.sorted().map { byID[$0] ?? Choice(id: $0, name: $0) }
    }
}
