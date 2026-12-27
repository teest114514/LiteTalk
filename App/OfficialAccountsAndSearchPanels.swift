import AVFoundation
import ChatCore
import CoreImage
import SwiftUI
import UIKit

@MainActor
struct LegacyOfficialAccountsHubPanel: View {
    let store: DemoStore?
    let workspace: NativeWorkspace?
    @State private var section = 0
    @State private var openURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            Picker(AppLanguage.text("视图"), selection: $section) {
                Text(AppLanguage.text("订阅号动态")).tag(0)
                Text(AppLanguage.text("已关注公众号")).tag(1)
            }
            .pickerStyle(.segmented)
            .padding()

            List {
                let accounts = officialAccounts
                let listing = store?.conversationListing("", categories: [])
                if accounts.isEmpty {
                    ContentUnavailableView(
                        AppLanguage.text("暂无公众号会话"),
                        systemImage: "newspaper",
                        description: Text(AppLanguage.text("收到公众号推送或同步通讯录后将在此聚合展示。"))
                    )
                } else if section == 0 {
                    ForEach(accounts, id: \.id) { chat in
                        let latest = listing?.latest[chat.id]
                        NavigationLink {
                            OfficialAccountProfileView(bizUsername: chat.id, displayTitle: store?.currentTitle(chat) ?? chat.title, workspace: workspace, store: store)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(store?.currentTitle(chat) ?? chat.title).font(.headline)
                                    Spacer()
                                    if let latest {
                                        Text(latest.date, format: .dateTime.month().day().hour().minute())
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                if let body = latest?.body, !body.isEmpty {
                                    Text(body)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } else {
                    ForEach(accounts, id: \.id) { chat in
                        NavigationLink {
                            OfficialAccountProfileView(bizUsername: chat.id, displayTitle: store?.currentTitle(chat) ?? chat.title, workspace: workspace, store: store)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "doc.richtext.fill")
                                    .font(.title2)
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store?.currentTitle(chat) ?? chat.title).font(.headline)
                                    Text(chat.id).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(AppLanguage.text("订阅号与公众号"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $openURL) { url in
            WeChatWebViewerSheet(initialURL: url, workspace: workspace)
        }
    }

    private var officialAccounts: [Chat] {
        guard let store else { return [] }
        return store.chats.filter { $0.id.hasPrefix("gh_") && !store.isContactRemoved($0.id) }
    }
}

@MainActor
struct OfficialAccountProfileView: View {
    let bizUsername: String
    let displayTitle: String
    let workspace: NativeWorkspace?
    var store: DemoStore? = nil

    @State private var profile: BizProfilePayload?
    @State private var articles: [BizArticlePayload] = []
    @State private var selectedTab = 0
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var selectedURL: URL?
    @State private var miniProgramToOpen: MiniProgramLaunchInfo?
    @State private var showWeRunPanel = false
    @State private var serviceNotice: String?
    @State private var showServicesSheet = false
    @State private var followBusy = false
    @State private var showUnfollowConfirm = false
    @State private var followOverride: Bool? = nil

    private struct PushGroup: Identifiable {
        let id: String
        let createTime: UInt32
        let items: [BizArticlePayload]
    }

    private var directoryContact: ContactProfile? {
        store?.snapshot.directory?.contacts[bizUsername]
    }

    private var isServiceAccount: Bool {
        if let st = profile?.serviceType {
            return st == 1
        }
        return directoryContact?.businessKind == .service
    }

    private var resolvedTitle: String {
        if let nick = profile?.nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !nick.isEmpty {
            return nick
        }
        return displayTitle
    }

    private var resolvedRegion: String? {
        if let r = profile?.region?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty {
            return r
        }
        let p = directoryContact?.province?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let c = directoryContact?.city?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let joined = [p, c].filter { !$0.isEmpty }.joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }

    private func isLikelyBase64Blob(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 24 else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=_-")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private var resolvedSignature: String? {
        if let s = profile?.signature?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, !isLikelyBase64Blob(s) {
            return s
        }
        if let s = directoryContact?.signature?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, !isLikelyBase64Blob(s) {
            return s
        }
        return nil
    }

    private var resolvedMenuButtons: [BizMenuButtonPayload] {
        profile?.menuButtons ?? []
    }

    private var hasServiceTab: Bool {
        !resolvedMenuButtons.isEmpty || bizUsername == "gh_43f2581f6fd6"
    }

    private var bizChat: Chat {
        if let existing = store?.chats.first(where: { $0.id == bizUsername }) {
            return existing
        }
        return Chat(
            id: bizUsername,
            title: resolvedTitle,
            symbol: "newspaper.fill",
            tint: 2,
            group: false
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection
                tabBarSection

                if selectedTab == 3 && hasServiceTab {
                    feedSection
                } else {
                    feedSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(isServiceAccount ? AppLanguage.text("服务号") : AppLanguage.text("公众号"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load(offsetBase64: nil) }
        .task { await load(offsetBase64: nil) }
        .sheet(isPresented: $showServicesSheet) {
            ServiceAccountFuwuSheet(
                bizUsername: bizUsername,
                menuButtons: resolvedMenuButtons,
                store: store,
                workspace: workspace,
                onSelectButton: { btn in
                    showServicesSheet = false
                    triggerMenuButton(btn)
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.hidden)
        }
        .sheet(item: $selectedURL) { url in
            WeChatWebViewerSheet(initialURL: url, workspace: workspace)
        }
        .sheet(isPresented: $showWeRunPanel) {
            NavigationStack {
                CardAndWeRunPanel(store: store, workspace: workspace)
            }
        }
        .fullScreenCover(item: $miniProgramToOpen) { launch in
            MiniProgramLaunchSheet(launch: launch, workspace: workspace) { url in
                selectedURL = url
            }
        }
        .confirmationDialog(
            AppLanguage.text("确定不再关注「\(resolvedTitle)」吗？"),
            isPresented: $showUnfollowConfirm,
            titleVisibility: .visible
        ) {
            Button(AppLanguage.text("不再关注"), role: .destructive) {
                Task { await toggleFollow(false) }
            }
            Button(AppLanguage.text("取消"), role: .cancel) {}
        }
        .alert(
            AppLanguage.text("服务菜单"),
            isPresented: Binding(
                get: { serviceNotice != nil },
                set: { if !$0 { serviceNotice = nil } }
            )
        ) {
            Button(AppLanguage.text("知道了"), role: .cancel) { serviceNotice = nil }
        } message: {
            Text(serviceNotice ?? "")
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                profileAvatar
                VStack(alignment: .leading, spacing: 4) {
                    Text(resolvedTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)

                    if let verify = profile?.verifyInfo, !verify.isEmpty {
                        HStack(spacing: 5) {
                            Text(verify)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Image(systemName: "checkmark.seal.fill")
                                .font(.caption)
                                .foregroundStyle(.blue)
                        }
                    } else if profile?.isVerified == true {
                        HStack(spacing: 5) {
                            Text(isServiceAccount ? AppLanguage.text("微信认证服务号") : AppLanguage.text("微信认证公众号"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Image(systemName: "checkmark.seal.fill")
                                .font(.caption)
                                .foregroundStyle(.blue)
                        }
                    }

                    if let region = resolvedRegion {
                        Text(region)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }

            if let sig = resolvedSignature {
                Text(sig)
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.9))
                    .lineSpacing(3)
            }

            if let statsLine = friendAndOriginalStatsLine {
                Text(statsLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                let subscribed = followOverride ?? profile?.isSubscribed ?? (store != nil)
                Button {
                    if subscribed {
                        showUnfollowConfirm = true
                    } else {
                        Task { await toggleFollow(true) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if followBusy {
                            ProgressView().scaleEffect(0.75)
                        }
                        Text(
                            subscribed
                                ? (isServiceAccount ? AppLanguage.text("已关注服务号") : AppLanguage.text("已关注公众号"))
                                : (isServiceAccount ? AppLanguage.text("关注服务号") : AppLanguage.text("关注公众号"))
                        )
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(subscribed ? Color.primary : Color.white)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(
                        subscribed ? Color(.tertiarySystemFill) : Color.green,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(followBusy)

                if let store {
                    NavigationLink {
                        Conversation(chat: bizChat, store: store, native: workspace)
                    } label: {
                        Text(AppLanguage.text("私信"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
    }

    private var friendAndOriginalStatsLine: String? {
        var parts: [String] = []
        if let fstr = profile?.friendSubscribeStr, !fstr.isEmpty {
            parts.append(fstr)
        } else if let fcnt = profile?.friendSubscribeCount, fcnt > 0 {
            parts.append("\(fcnt)个朋友关注")
        }
        if let ostr = profile?.originalContentStr, !ostr.isEmpty {
            parts.append(ostr)
        } else if let ocnt = profile?.originalArticleCount, ocnt > 0 {
            parts.append("原创 \(ocnt) 篇")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var profileAvatar: some View {
        if let urlStr = profile?.brandIconUrl, let url = URL(string: urlStr) {
            AsyncImage(url: url) { phase in
                if case .success(let img) = phase {
                    img.resizable().scaledToFill()
                } else {
                    fallbackCircleAvatar
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(Circle())
        } else {
            fallbackCircleAvatar
        }
    }

    @ViewBuilder
    private var fallbackCircleAvatar: some View {
        if let store {
            Avatar(chat: bizChat, size: 64, store: store, workspace: workspace)
                .clipShape(Circle())
        } else {
            Image(systemName: "building.2.crop.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.blue)
        }
    }

    private var tabBarSection: some View {
        HStack(spacing: 24) {
            tabButton(title: AppLanguage.text("全部"), tag: 0)
            tabButton(title: AppLanguage.text("贴图"), tag: 1)
            tabButton(title: AppLanguage.text("文章"), tag: 2)
            if hasServiceTab {
                tabButton(title: AppLanguage.text("服务"), tag: 3, showMenuIcon: true)
            }
            Spacer()
        }
        .padding(.top, 4)
    }

    private func tabButton(title: String, tag: Int, showMenuIcon: Bool = false) -> some View {
        let active = selectedTab == tag
        return Button {
            if tag == 3 {
                showServicesSheet = true
            } else {
                selectedTab = tag
            }
        } label: {
            VStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? .primary : .secondary)
                    if showMenuIcon {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption2)
                            .foregroundStyle(active ? .primary : .secondary)
                    }
                }
                Rectangle()
                    .fill(active ? Color.primary : Color.clear)
                    .frame(height: 2)
            }
            .fixedSize()
        }
        .buttonStyle(.plain)
    }

    private var filteredArticles: [BizArticlePayload] {
        switch selectedTab {
        case 1:
            return articles.filter { ($0.itemShowType ?? 0) == 8 }
        case 2:
            return articles.filter { ($0.itemShowType ?? 0) != 8 }
        default:
            return articles
        }
    }

    private var groupedArticles: [PushGroup] {
        var groups: [PushGroup] = []
        var indexMap: [String: Int] = [:]
        for art in filteredArticles {
            let key = (art.groupId ?? 0) != 0 ? "g-\(art.groupId!)" : "t-\(art.createTime / 60)"
            if let idx = indexMap[key] {
                let existing = groups[idx]
                groups[idx] = PushGroup(id: existing.id, createTime: existing.createTime, items: existing.items + [art])
            } else {
                indexMap[key] = groups.count
                groups.append(PushGroup(id: key, createTime: art.createTime, items: [art]))
            }
        }
        return groups
    }

    @ViewBuilder
    private var feedSection: some View {
        if loading && articles.isEmpty {
            HStack {
                Spacer()
                ProgressView(AppLanguage.text("正在加载主页内容…"))
                Spacer()
            }
            .padding(.vertical, 36)
        } else if groupedArticles.isEmpty {
            let connected = workspace?.phase == .connected
            Text(errorMessage ?? AppLanguage.text(connected ? "暂无可展示的内容" : "连接微信账号后可加载历史内容。"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 36)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            LazyVStack(spacing: 14) {
                ForEach(groupedArticles) { group in
                    pushGroupCard(group)
                }
                if profile?.hasMore == true, let offset = profile?.nextOffsetBase64 {
                    Button {
                        Task { await load(offsetBase64: offset) }
                    } label: {
                        HStack {
                            Spacer()
                            if loading { ProgressView().padding(.trailing, 6) }
                            Text(AppLanguage.text("加载更多"))
                                .font(.subheadline.weight(.medium))
                            Spacer()
                        }
                        .padding(.vertical, 12)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(loading)
                }
            }
        }
    }

    private func pushGroupCard(_ group: PushGroup) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if group.createTime > 0 {
                Text(formatPushDate(group.createTime))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }

            if let first = group.items.first {
                heroArticleRow(first)
                ForEach(Array(group.items.dropFirst())) { art in
                    Divider()
                        .padding(.horizontal, 14)
                    compactArticleRow(art)
                }
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func heroArticleRow(_ art: BizArticlePayload) -> some View {
        Button {
            if let url = URL(string: art.contentUrl) {
                selectedURL = url
            }
        } label: {
            if let cover = art.coverUrl, let url = URL(string: cover) {
                ZStack(alignment: .bottomLeading) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFill()
                        default:
                            Rectangle().fill(Color(.tertiarySystemFill))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 176)
                    .clipped()

                    LinearGradient(
                        colors: [.clear, .black.opacity(0.45), .black.opacity(0.82)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 110)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(art.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if let stats = articleStatsText(art) {
                            Text(stats)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    .padding(14)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(art.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let stats = articleStatsText(art) ?? (!art.digest.isEmpty ? art.digest : nil) {
                        Text(stats)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
    }

    private func compactArticleRow(_ art: BizArticlePayload) -> some View {
        Button {
            if let url = URL(string: art.contentUrl) {
                selectedURL = url
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(art.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    if let stats = articleStatsText(art) ?? (!art.digest.isEmpty ? art.digest : nil) {
                        Text(stats)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let thumbStr = art.coverUrlSquare ?? art.coverUrl, let url = URL(string: thumbStr) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFill()
                        default:
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(.tertiarySystemFill))
                        }
                    }
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
    }

    private var serviceTabSection: some View {
        VStack(spacing: 12) {
            if bizUsername == "gh_43f2581f6fd6" {
                NavigationLink {
                    CardAndWeRunPanel(store: store, workspace: workspace)
                } label: {
                    HStack {
                        Label(AppLanguage.text("打开微信运动排行榜"), systemImage: "figure.walk")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.teal)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if !resolvedMenuButtons.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(resolvedMenuButtons.enumerated()), id: \.element.id) { idx, btn in
                        if idx > 0 { Divider().padding(.horizontal, 14) }
                        if btn.subButtons.isEmpty {
                            Button {
                                triggerMenuButton(btn)
                            } label: {
                                HStack {
                                    Text(btn.name)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(14)
                            }
                            .buttonStyle(.plain)
                        } else {
                            DisclosureGroup {
                                ForEach(btn.subButtons) { sub in
                                    Button {
                                        triggerMenuButton(sub)
                                    } label: {
                                        HStack {
                                            Text(sub.name)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                            Spacer()
                                        }
                                        .padding(.vertical, 8)
                                    }
                                    .buttonStyle(.plain)
                                }
                            } label: {
                                Text(btn.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                            }
                            .padding(14)
                        }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    private func triggerMenuButton(_ button: BizMenuButtonPayload) {
        let lowerNative = (button.nativeUrl ?? "").lowercased()
        let lowerEcsNative = (button.ecsNativeUri ?? "").lowercased()
        if lowerNative.contains("devicerankview")
            || lowerNative.contains("rankmyhomepage")
            || lowerEcsNative.contains("devicerankview")
            || lowerEcsNative.contains("rankmyhomepage") {
            showWeRunPanel = true
            return
        }
        if let launch = button.resolvedMiniProgramLaunch(
            bizUsername: bizUsername,
            accountUsername: store?.snapshot.account,
            accountDisplayName: workspace?.accountDisplayName
        ) {
            miniProgramToOpen = launch
            return
        }
        if let url = button.resolvedFallbackWebURL {
            selectedURL = url
            return
        }
        if button.buttonType == 5 {
            serviceNotice = AppLanguage.text("未能从菜单配置解析到小程序信息（\(button.name)）。")
            return
        }
        guard let workspace, workspace.phase == .connected else {
            serviceNotice = AppLanguage.text("连接微信账号后可触发该服务菜单。")
            return
        }
        Task {
            switch await workspace.callMobileFeature("biz_menu_click", params: [
                "biz_username": bizUsername,
                "button_id": button.id,
                "key": button.key,
                "click_type": 1,
            ]) {
            case .success:
                serviceNotice = AppLanguage.text("已触发「\(button.name)」")
            case .failure(let err):
                serviceNotice = err.message
            }
        }
    }

    private func articleStatsText(_ art: BizArticlePayload) -> String? {
        let r = art.readNum ?? 0
        let l = art.likeNum ?? 0
        if r == 0 && l == 0 { return nil }
        var parts: [String] = []
        if r > 0 { parts.append("阅读 \(formatWeChatCount(r))") }
        if l > 0 { parts.append("赞 \(formatWeChatCount(l))") }
        return parts.joined(separator: "  ")
    }

    private func formatWeChatCount(_ n: UInt32) -> String {
        if n >= 100_000 { return "10万+" }
        if n >= 10_000 {
            let val = Double(n) / 10_000.0
            let s = String(format: "%.1f", val)
            return s.hasSuffix(".0") ? "\(s.dropLast(2))万" : "\(s)万"
        }
        return "\(n)"
    }

    private func formatPushDate(_ ts: UInt32) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ts))
        let cal = Calendar.current
        if cal.isDateInToday(date) { return AppLanguage.text("今天") }
        if cal.isDateInYesterday(date) { return AppLanguage.text("昨天") }
        if let days = cal.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "zh_CN")
            fmt.dateFormat = "EEEE"
            return fmt.string(from: date)
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = cal.isDate(date, equalTo: Date(), toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
        return fmt.string(from: date)
    }

    private func load(offsetBase64: String?) async {
        guard let workspace, workspace.phase == .connected else {
            errorMessage = AppLanguage.text("连接微信账号后可加载公众号历史文章。")
            return
        }
        loading = true
        errorMessage = nil
        var params: [String: Any] = ["biz_username": bizUsername, "page_size": 10]
        if let offsetBase64 { params["offset_base64"] = offsetBase64 }
        let res = await workspace.callMobileFeature("biz_profile_v2", params: params)
        loading = false
        switch res {
        case .success(let reply):
            if let p = reply.bizProfile {
                if offsetBase64 == nil {
                    profile = p
                    articles = p.articles
                    store?.applyBusinessFollowStatus(bizUsername, subscribed: p.isSubscribed)
                } else {
                    if let existing = profile {
                        profile = BizProfilePayload(
                            username: existing.username,
                            nickname: existing.nickname ?? p.nickname,
                            brandIconUrl: existing.brandIconUrl ?? p.brandIconUrl,
                            serviceType: existing.serviceType ?? p.serviceType,
                            originalArticleCount: existing.originalArticleCount,
                            friendSubscribeCount: existing.friendSubscribeCount,
                            originalContentStr: existing.originalContentStr ?? p.originalContentStr,
                            friendSubscribeStr: existing.friendSubscribeStr ?? p.friendSubscribeStr,
                            signature: existing.signature ?? p.signature,
                            verifyInfo: existing.verifyInfo ?? p.verifyInfo,
                            isVerified: existing.isVerified ?? p.isVerified,
                            region: existing.region ?? p.region,
                            isSubscribed: existing.isSubscribed,
                            articles: articles + p.articles,
                            menuButtons: existing.menuButtons ?? p.menuButtons,
                            nextOffsetBase64: p.nextOffsetBase64,
                            hasMore: p.hasMore
                        )
                    } else {
                        profile = p
                    }
                    articles.append(contentsOf: p.articles)
                }
            }
        case .failure(let err):
            errorMessage = err.message
        }
    }

    private func toggleFollow(_ follow: Bool) async {
        guard let workspace, workspace.phase == .connected else {
            serviceNotice = AppLanguage.text("连接微信账号后可关注或取消关注。")
            return
        }
        followBusy = true
        let res = await workspace.callMobileFeature("biz_follow", params: [
            "biz_username": bizUsername,
            "follow": follow,
        ])
        followBusy = false
        switch res {
        case .success(let reply):
            let now = reply.bizFollow?.isSubscribed ?? follow
            followOverride = now
            store?.applyBusinessFollowStatus(bizUsername, subscribed: now)
            serviceNotice = now ? AppLanguage.text("已关注") : AppLanguage.text("已取消关注")
            await load(offsetBase64: nil)
            followOverride = now
            await workspace.refreshDirectory()
        case .failure(let err):
            serviceNotice = err.message
        }
    }
}

private struct ServiceFuwuFlowLayout: Layout {
    var spacing: CGFloat = 10
    var rowSpacing: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: proposal.width ?? x, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}

@MainActor
private struct ServiceAccountFuwuSheet: View {
    let bizUsername: String
    let menuButtons: [BizMenuButtonPayload]
    let store: DemoStore?
    let workspace: NativeWorkspace?
    let onSelectButton: (BizMenuButtonPayload) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 32, height: 32)
                                .background(Color(.tertiarySystemFill), in: Circle())
                        }
                        .buttonStyle(.plain)
                        Spacer()
                    }
                    Text(AppLanguage.text("服务号提供的服务"))
                        .font(.headline)
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if bizUsername == "gh_43f2581f6fd6" {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(AppLanguage.text("快捷服务"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                NavigationLink {
                                    CardAndWeRunPanel(store: store, workspace: workspace)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(AppLanguage.text("微信运动排行榜"))
                                        Image(systemName: "figure.walk")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                            Divider()
                        }

                        ForEach(Array(menuButtons.enumerated()), id: \.offset) { idx, group in
                            if idx > 0 {
                                Divider()
                            }
                            VStack(alignment: .leading, spacing: 12) {
                                Text(group.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)

                                let items = group.subButtons.isEmpty ? [group] : group.subButtons
                                ServiceFuwuFlowLayout(spacing: 10, rowSpacing: 10) {
                                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                        Button {
                                            onSelectButton(item)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(item.name)
                                                    .font(.subheadline)
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                if let iconName = iconSystemName(for: item) {
                                                    Image(systemName: iconName)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            .padding(.horizontal, 13)
                                            .padding(.vertical, 9)
                                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .background(Color(.systemGroupedBackground))
        }
    }

    private func iconSystemName(for item: BizMenuButtonPayload) -> String? {
        switch item.showIconType ?? 0 {
        case 1: return "link"
        case 2: return "circle.grid.2x2"
        case 3: return "doc.plaintext"
        case 4: return "bubble.left"
        case 5: return "qrcode.viewfinder"
        case 6, 7: return "bag"
        case 9: return "person"
        default:
            if item.value.hasPrefix("http://") || item.value.hasPrefix("https://") ||
                (item.nativeUrl?.hasPrefix("http") == true) {
                return "link"
            }
            if item.actType == 1 {
                return "bubble.left"
            }
            return nil
        }
    }
}

private enum WeChatSearchVertical: String, CaseIterable, Identifiable {
    case all
    case moments
    case articles
    case officialAccounts
    case serviceAccounts
    case weapp
    case channels
    case music
    case audio
    case sticker
    case wxIndex
    case service
    case wiki
    case qa
    case news
    case shop
    case novel
    case web

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return AppLanguage.text("综合")
        case .moments: return AppLanguage.text("朋友圈")
        case .articles: return AppLanguage.text("文章")
        case .officialAccounts: return AppLanguage.text("公众号")
        case .serviceAccounts: return AppLanguage.text("服务号")
        case .weapp: return AppLanguage.text("小程序")
        case .channels: return AppLanguage.text("视频号")
        case .music: return AppLanguage.text("音乐")
        case .audio: return AppLanguage.text("听一听")
        case .sticker: return AppLanguage.text("表情")
        case .wxIndex: return AppLanguage.text("微信指数")
        case .service: return AppLanguage.text("服务")
        case .wiki: return AppLanguage.text("百科")
        case .qa: return AppLanguage.text("问答")
        case .news: return AppLanguage.text("资讯")
        case .shop: return AppLanguage.text("商品")
        case .novel: return AppLanguage.text("读书")
        case .web: return AppLanguage.text("网页")
        }
    }

    var placeholder: String {
        switch self {
        case .all: return AppLanguage.text("搜索文章、公众号、小程序、视频号…")
        case .moments: return AppLanguage.text("搜索朋友圈")
        case .articles: return AppLanguage.text("搜索文章")
        case .officialAccounts: return AppLanguage.text("搜索公众号")
        case .serviceAccounts: return AppLanguage.text("搜索服务号")
        case .weapp: return AppLanguage.text("搜索小程序")
        case .channels: return AppLanguage.text("搜索视频号")
        case .music: return AppLanguage.text("搜索音乐、歌手")
        case .audio: return AppLanguage.text("搜索音频、播客")
        case .sticker: return AppLanguage.text("搜索表情")
        case .wxIndex: return AppLanguage.text("搜索关键词热度趋势（微信指数）")
        case .service: return AppLanguage.text("搜索服务")
        case .wiki: return AppLanguage.text("搜索百科")
        case .qa: return AppLanguage.text("搜索问答")
        case .news: return AppLanguage.text("搜索热点资讯")
        case .shop: return AppLanguage.text("搜索商品")
        case .novel: return AppLanguage.text("搜索读书、小说")
        case .web: return AppLanguage.text("搜索网页")
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "magnifyingglass"
        case .moments: return "camera.aperture"
        case .articles: return "doc.text"
        case .officialAccounts: return "newspaper"
        case .serviceAccounts: return "megaphone"
        case .weapp: return "app.dashed"
        case .channels: return "play.rectangle"
        case .music: return "music.note"
        case .audio: return "headphones"
        case .sticker: return "face.smiling"
        case .wxIndex: return "chart.xyaxis.line"
        case .service: return "wrench.and.screwdriver"
        case .wiki: return "book.closed"
        case .qa: return "questionmark.bubble"
        case .news: return "flame"
        case .shop: return "bag"
        case .novel: return "books.vertical"
        case .web: return "globe"
        }
    }

    var accentColor: Color {
        switch self {
        case .all, .articles: return Color(red: 0.03, green: 0.76, blue: 0.38)
        case .moments: return Color(red: 0.34, green: 0.42, blue: 0.58)
        case .officialAccounts, .serviceAccounts: return .blue
        case .weapp: return .purple
        case .channels, .shop, .news: return .orange
        case .music, .audio: return .pink
        case .sticker: return .yellow
        case .wxIndex: return Color(red: 0.03, green: 0.76, blue: 0.38)
        case .service, .wiki: return .teal
        case .qa: return .indigo
        case .novel: return .brown
        case .web: return .cyan
        }
    }

    /// Verticals featured in the WeChat 8.0.81 "搜索指定内容" landing grid.
    static let specifyGridItems: [WeChatSearchVertical] = [
        .moments, .articles, .officialAccounts,
        .weapp, .channels, .serviceAccounts,
        .music, .audio, .sticker,
        .wxIndex, .service, .wiki,
        .qa, .news, .shop,
        .novel,
    ]
}

private enum MomentsSearchTimeScope: String, CaseIterable, Identifiable {
    case all = "全部时间"
    case week = "近一周"
    case month = "近一月"
    case halfYear = "近半年"

    var id: String { rawValue }
    var cutoffTimestamp: UInt32? {
        let now = UInt32(Date().timeIntervalSince1970)
        switch self {
        case .all: return nil
        case .week: return now > 7 * 86400 ? now - 7 * 86400 : 0
        case .month: return now > 30 * 86400 ? now - 30 * 86400 : 0
        case .halfYear: return now > 180 * 86400 ? now - 180 * 86400 : 0
        }
    }
}

private enum SearchActiveSheet: Identifiable {
    case web(URL)
    case miniProgram(MiniProgramLaunchInfo)
    case finderVideo(FinderFeedPayload)
    case finderCreator(username: String)
    case sticker(GlobalSearchResultPayload)
    case momentDetail(postId: String)
    case tingPlayer
    case settings

    var id: String {
        switch self {
        case .web(let url): return "web:\(url.absoluteString)"
        case .miniProgram(let info): return "mp:\(info.id)"
        case .finderVideo(let feed): return "finder:\(feed.id)"
        case .finderCreator(let u): return "creator:\(u)"
        case .sticker(let item): return "sticker:\(item.id)"
        case .momentDetail(let pid): return "moment:\(pid)"
        case .tingPlayer: return "tingPlayer"
        case .settings: return "settings"
        }
    }
}

@MainActor
struct GlobalWebSearchPanel: View {
    let workspace: NativeWorkspace?
    var store: DemoStore? = nil

    @Environment(\.scenePhase) private var scenePhase
    @State private var query = ""
    @State private var selectedVertical: WeChatSearchVertical = .all
    @State private var scopedVertical: WeChatSearchVertical? = nil
    @State private var results: [GlobalSearchResultPayload] = []
    @State private var suggestions: [String] = []
    @State private var relatedQueries: [String] = []
    @State private var hotWords: [String] = []
    @State private var history: [String] = []
    @State private var historyExpanded = false
    @State private var nextOffset: UInt32 = 0
    @State private var hasMore = false
    @State private var searching = false
    @State private var loadingMore = false
    @State private var loadingGuide = false
    @State private var hasSubmitted = false
    @State private var errorMessage: String?
    @State private var activeSheet: SearchActiveSheet?
    @State private var weappInfoNotice: GlobalSearchResultPayload?
    @State private var favoritePreviewNotice: GlobalSearchResultPayload?
    @State private var suggestTask: Task<Void, Never>? = nil
    @FocusState private var searchFocused: Bool
    @ObservedObject private var tingPlayer = TingAudioPlayerController.shared
    @State private var dictation = VoiceDictationController()
    @State private var editingHistory = false
    @State private var momentsTimeScope: MomentsSearchTimeScope = .all
    @State private var momentsAuthorFilter: String? = nil
    @State private var momentsCursor: String? = nil
    @StateObject private var speechNarrator = SearchSpeechNarrator()
    @AppStorage("xiaomei.search.showRecent.v1") private var showRecentSection = true
    @AppStorage("xiaomei.search.showHot.v1") private var showHotSection = true

    private static let historyKey = "xiaomei.websearch.history.v1"
    private let wechatGreen = Color(red: 0.03, green: 0.76, blue: 0.38)
    private let wechatLinkBlue = Color(red: 0.34, green: 0.42, blue: 0.58)

    var body: some View {
        VStack(spacing: 0) {
            weChatSearchBar
            if hasSubmitted {
                verticalTabBar
                Divider()
            }
            contentArea
                .scrollDismissesKeyboard(.interactively)
            if let currentTrack = tingPlayer.currentTrack {
                TingMiniPlayerBar(player: tingPlayer, track: currentTrack, workspace: workspace)
            }
        }
        .onDisappear {
            suggestTask?.cancel()
            speechNarrator.stop()
            dictation.stopDictation()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active {
                dictation.stopDictation()
            }
        }
        .background(Color(.systemGroupedBackground))
        .onChange(of: query) { _, newVal in
            let trimmed = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                suggestTask?.cancel()
                hasSubmitted = false
                results = []
                suggestions = []
                relatedQueries = []
                errorMessage = nil
                return
            }
            if hasSubmitted {
                hasSubmitted = false
            }
            scheduleSuggest(query: trimmed)
        }
        .onChange(of: selectedVertical) { _, newVertical in
            if scopedVertical != nil && scopedVertical != newVertical && newVertical != .all {
                scopedVertical = newVertical
            }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if hasSubmitted && !trimmed.isEmpty {
                Task { await search(offset: 0) }
            }
        }
        .onChange(of: tingPlayer.showFullPlayer) { _, show in
            if show {
                activeSheet = .tingPlayer
            } else if case .tingPlayer = activeSheet {
                activeSheet = nil
            }
        }
        .task {
            loadHistory()
            await loadGuide()
        }
        .navigationTitle(AppLanguage.text("搜一搜"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $activeSheet, onDismiss: {
            if tingPlayer.showFullPlayer {
                tingPlayer.showFullPlayer = false
            }
        }) { sheet in
            switch sheet {
            case .web(let url):
                WeChatWebViewerSheet(initialURL: url, workspace: workspace)
            case .miniProgram(let launch):
                MiniProgramLaunchSheet(launch: launch, workspace: workspace) { fallbackURL in
                    activeSheet = .web(fallbackURL)
                }
            case .finderVideo(let feed):
                FinderVideoDetailSheet(
                    feed: feed,
                    workspace: workspace,
                    initialLiked: false,
                    initialFaved: false,
                    onLikeChanged: { _ in },
                    onFavChanged: { _ in }
                )
            case .finderCreator(let username):
                FinderCreatorProfileSheet(username: username, workspace: workspace)
            case .sticker(let item):
                SearchStickerPreviewSheet(item: item)
            case .momentDetail(let postId):
                if let workspace {
                    NavigationStack {
                        MomentDetailView(workspace: workspace, postId: postId)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button(AppLanguage.text("关闭")) { activeSheet = nil }
                                }
                            }
                    }
                }
            case .tingPlayer:
                TingFullPlayerSheet(player: tingPlayer, workspace: workspace, store: store)
            case .settings:
                SearchPageSettingsSheet(
                    showRecent: $showRecentSection,
                    showHot: $showHotSection,
                    onClearHistory: {
                        history = []
                        UserDefaults.standard.removeObject(forKey: Self.historyKey)
                    }
                )
            }
        }
        .alert(
            AppLanguage.text("小程序信息"),
            isPresented: Binding(
                get: { weappInfoNotice != nil },
                set: { if !$0 { weappInfoNotice = nil } }
            )
        ) {
            if let item = weappInfoNotice, let id = item.weappAppId ?? item.weappUsername {
                Button(AppLanguage.text("复制小程序 ID")) {
                    UIPasteboard.general.string = id
                }
            }
            Button(AppLanguage.text("好"), role: .cancel) { weappInfoNotice = nil }
        } message: {
            if let item = weappInfoNotice {
                Text("\(item.title)\nID: \(item.weappAppId ?? item.weappUsername ?? "")\n\(item.weappPath ?? "")")
            }
        }
        .alert(
            favoritePreviewNotice?.title ?? AppLanguage.text("收藏内容"),
            isPresented: Binding(
                get: { favoritePreviewNotice != nil },
                set: { if !$0 { favoritePreviewNotice = nil } }
            )
        ) {
            if let item = favoritePreviewNotice {
                let copyText = item.summary.isEmpty ? item.title : item.summary
                if !copyText.isEmpty {
                    Button(AppLanguage.text("复制内容")) {
                        UIPasteboard.general.string = copyText
                    }
                }
            }
            Button(AppLanguage.text("好"), role: .cancel) { favoritePreviewNotice = nil }
        } message: {
            if let item = favoritePreviewNotice {
                let meta = [item.source, item.publishTime].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
                Text([item.summary, meta].filter { !$0.isEmpty }.joined(separator: "\n\n"))
            }
        }
    }

    private var weChatSearchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                if let scoped = scopedVertical {
                    HStack(spacing: 4) {
                        Text(scoped.title)
                            .font(.caption.weight(.semibold))
                        Button {
                            scopedVertical = nil
                            selectedVertical = .all
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(scoped.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(scoped.accentColor)
                }

                TextField((scopedVertical ?? selectedVertical).placeholder, text: $query)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit {
                        Task { await search(offset: 0) }
                    }

                if !query.isEmpty {
                    Button {
                        query = ""
                        hasSubmitted = false
                        results = []
                        suggestions = []
                        relatedQueries = []
                        errorMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    if dictation.isRecording {
                        dictation.stopDictation()
                    } else {
                        Task {
                            await dictation.startDictation { partial in
                                query = partial
                            }
                        }
                    }
                } label: {
                    Image(systemName: dictation.isRecording ? "waveform.circle.fill" : "mic")
                        .font(.subheadline)
                        .foregroundStyle(dictation.isRecording ? wechatGreen : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLanguage.text("语音输入"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    searchFocused = false
                    Task { await search(offset: 0) }
                } label: {
                    Text(AppLanguage.text("搜索"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(wechatGreen)
                }
                .buttonStyle(.plain)
            } else if scopedVertical != nil {
                Button {
                    scopedVertical = nil
                    selectedVertical = .all
                    searchFocused = false
                } label: {
                    Text(AppLanguage.text("取消"))
                        .font(.subheadline)
                        .foregroundStyle(wechatLinkBlue)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.systemGroupedBackground))
    }

    private var verticalTabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(WeChatSearchVertical.allCases) { v in
                        let selected = selectedVertical == v
                        Button {
                            selectedVertical = v
                            scopedVertical = (v == .all) ? nil : v
                        } label: {
                            VStack(spacing: 6) {
                                Text(v.title)
                                    .font(.subheadline.weight(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? wechatGreen : .primary)
                                Capsule()
                                    .fill(selected ? wechatGreen : .clear)
                                    .frame(width: 22, height: 2.5)
                            }
                            .padding(.top, 6)
                        }
                        .buttonStyle(.plain)
                        .id(v.id)
                    }
                }
                .padding(.horizontal, 16)
            }
            .onChange(of: selectedVertical) { _, target in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(target.id, anchor: .center)
                }
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
    }

    @ViewBuilder
    private var contentArea: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty && !hasSubmitted {
            landingGuideScrollView
        } else if !hasSubmitted {
            suggestionListView(trimmed: trimmed)
        } else {
            resultsListView
        }
    }

    private var landingGuideScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let scoped = scopedVertical {
                    HStack(spacing: 10) {
                        Image(systemName: scoped.systemImage)
                            .font(.title3)
                            .foregroundStyle(scoped.accentColor)
                            .frame(width: 38, height: 38)
                            .background(scoped.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(AppLanguage.text("正在搜索"))\(scoped.title)")
                                .font(.headline)
                            Text(scoped.placeholder)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    if scoped == .wxIndex {
                        wxIndexQuickCard
                    }
                } else {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkle.magnifyingglass")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(wechatGreen)
                            Text(AppLanguage.text("微信搜一搜"))
                                .font(.title3.weight(.semibold))
                        }
                        Text(AppLanguage.text("搜索指定内容"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10),
                        ],
                        spacing: 12
                    ) {
                        ForEach(WeChatSearchVertical.specifyGridItems) { v in
                            Button {
                                scopedVertical = v
                                selectedVertical = v
                                searchFocused = true
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: v.systemImage)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(v.accentColor)
                                        .frame(width: 18)
                                    Text(v.title)
                                        .font(.subheadline)
                                        .foregroundStyle(wechatLinkBlue)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if showRecentSection && !history.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(AppLanguage.text("最近在搜"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if editingHistory {
                                Button(AppLanguage.text("不再展示")) {
                                    showRecentSection = false
                                    editingHistory = false
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.trailing, 8)
                                Button(AppLanguage.text("清空")) {
                                    history = []
                                    UserDefaults.standard.removeObject(forKey: Self.historyKey)
                                    editingHistory = false
                                }
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(.trailing, 8)
                                Button(AppLanguage.text("完成")) {
                                    editingHistory = false
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(wechatGreen)
                            } else {
                                Button(AppLanguage.text("管理")) {
                                    editingHistory = true
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }

                        let visibleHistory = historyExpanded ? history : Array(history.prefix(6))
                        LazyVStack(spacing: 0) {
                            ForEach(visibleHistory, id: \.self) { term in
                                HStack(spacing: 10) {
                                    Button {
                                        submitQuery(term)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: "clock")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                            Text(term)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        removeHistoryTerm(term)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .padding(6)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                if term != visibleHistory.last {
                                    Divider().padding(.leading, 34)
                                }
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        if history.count > 6 {
                            Button {
                                historyExpanded.toggle()
                            } label: {
                                Text(historyExpanded ? AppLanguage.text("收起部分历史") : AppLanguage.text("查看全部历史"))
                                    .font(.caption)
                                    .foregroundStyle(wechatLinkBlue)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if showHotSection {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(AppLanguage.text("大家在搜"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if loadingGuide {
                            ProgressView().controlSize(.small)
                        } else {
                            Button {
                                Task { await loadGuide() }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                    Text(AppLanguage.text("换一换"))
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !hotWords.isEmpty {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10),
                            ],
                            spacing: 10
                        ) {
                            ForEach(Array(hotWords.enumerated()), id: \.offset) { idx, word in
                                Button {
                                    submitQuery(word)
                                } label: {
                                    HStack(spacing: 8) {
                                        if idx < 3 {
                                            Text("\(idx + 1)")
                                                .font(.caption2.bold())
                                                .foregroundStyle(.white)
                                                .frame(width: 18, height: 18)
                                                .background(
                                                    idx == 0 ? Color.red : (idx == 1 ? Color.orange : Color.yellow.opacity(0.85)),
                                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                )
                                        } else {
                                            Circle()
                                                .fill(Color.secondary.opacity(0.35))
                                                .frame(width: 5, height: 5)
                                                .padding(.horizontal, 6)
                                        }
                                        Text(word)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 10)
                                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else if !loadingGuide {
                        Text(AppLanguage.text("输入关键词即可全网搜一搜公众号、文章、视频号、小程序、朋友圈、微信指数与音乐"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                }

                HStack {
                    Spacer()
                    Button {
                        activeSheet = .settings
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "slider.horizontal.3")
                            Text(AppLanguage.text("页面设置"))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
    }

    private func suggestionListView(trimmed: String) -> some View {
        List {
            Section {
                Button {
                    submitQuery(trimmed)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(wechatGreen)
                        Text(AppLanguage.text("搜一搜 "))
                            .foregroundStyle(.primary)
                            + Text(trimmed)
                            .foregroundStyle(wechatGreen)
                            .fontWeight(.semibold)
                    }
                }
                .buttonStyle(.plain)
            }

            if !suggestions.isEmpty {
                Section(AppLanguage.text("搜索建议")) {
                    ForEach(suggestions, id: \.self) { sug in
                        Button {
                            submitQuery(sug)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "magnifyingglass")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(highlightedKeyword(sug, keyword: trimmed, color: wechatGreen))
                                    .font(.subheadline)
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !results.isEmpty {
                Section(AppLanguage.text("直达结果")) {
                    ForEach(results) { item in
                        resultRow(item)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder
    private var resultsListView: some View {
        if selectedVertical == .wxIndex {
            wxIndexResultsView
        } else {
            List {
                if selectedVertical == .moments {
                    Section {
                        momentsFilterBar
                    }
                }

            if searching {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(AppLanguage.text("正在搜索…"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else if let errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(errorMessage)
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                    Button(AppLanguage.text("重试")) {
                        Task { await search(offset: 0) }
                    }
                    .buttonStyle(.bordered)
                    .tint(wechatGreen)
                }
                .padding(.vertical, 4)
            } else if results.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(AppLanguage.text("未找到相关结果"))
                        .font(.subheadline.weight(.medium))
                    Text(AppLanguage.text("可尝试更换关键词或切换顶部标签分类。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else if selectedVertical == .sticker || results.allSatisfy({ ($0.itemType ?? $0.category) == "sticker" }) {
                Section(AppLanguage.text("表情结果")) {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10),
                        ],
                        spacing: 12
                    ) {
                        ForEach(results) { item in
                            SearchStickerGridTile(item: item) {
                                activeSheet = .sticker(item)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else {
                Section(AppLanguage.text("搜索结果")) {
                    ForEach(results) { item in
                        resultRow(item)
                    }
                }
            }

            if !relatedQueries.isEmpty {
                Section(AppLanguage.text("相关搜索")) {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8),
                        ],
                        spacing: 8
                    ) {
                        ForEach(relatedQueries, id: \.self) { rel in
                            Button {
                                submitQuery(rel)
                            } label: {
                                HStack {
                                    Text(rel)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            if hasMore && !searching {
                Section {
                    Button {
                        Task { await search(offset: nextOffset) }
                    } label: {
                        HStack {
                            Spacer()
                            if loadingMore {
                                ProgressView()
                            } else {
                                Text(AppLanguage.text("加载更多"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(wechatGreen)
                            }
                            Spacer()
                        }
                    }
                    .disabled(loadingMore)
                }
            }
        }
        .listStyle(.insetGrouped)
        }
    }

    private var wxIndexResultsView: some View {
        ScrollView {
            VStack(spacing: 16) {
                if searching {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(AppLanguage.text("正在搜索…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                } else if !results.isEmpty {
                    ForEach(results) { item in
                        Button {
                            handleTap(item)
                        } label: {
                            WxIndexResultCardView(item: item, highlightQuery: query)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 8) {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.25))
                            .frame(width: 24, height: 0.5)
                        Circle()
                            .fill(Color.secondary.opacity(0.35))
                            .frame(width: 3, height: 3)
                        Rectangle()
                            .fill(Color.secondary.opacity(0.25))
                            .frame(width: 24, height: 0.5)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "chart.xyaxis.line")
                            .font(.system(size: 32))
                            .foregroundStyle(wechatGreen)
                        Text(
                            errorMessage ?? String(
                                format: AppLanguage.text("暂未查询到「%@」的微信指数数据"),
                                query.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                        HStack(spacing: 10) {
                            if errorMessage != nil {
                                Button(AppLanguage.text("重试")) {
                                    Task { await search(offset: 0) }
                                }
                                .buttonStyle(.bordered)
                                .tint(wechatGreen)
                            }
                            Button {
                                openOfficialWxIndexMiniProgram(keyword: query)
                            } label: {
                                Text(AppLanguage.text("在微信指数小程序中查看"))
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 9)
                                    .background(wechatGreen, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .background(
                        Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
        }
        .background(Color(.systemGroupedBackground))
    }

    @ViewBuilder
    private func resultRow(_ item: GlobalSearchResultPayload) -> some View {
        let kind = item.itemType ?? item.category
        if kind == "moments" || kind == "moment" || (item.snsFeedId?.isEmpty == false) {
            Button {
                if let fid = item.snsFeedId, !fid.isEmpty, workspace != nil {
                    activeSheet = .momentDetail(postId: fid)
                } else {
                    handleTap(item)
                }
            } label: {
                SearchMomentResultRowView(item: item, highlightQuery: query, store: store, workspace: workspace)
            }
            .buttonStyle(.plain)
        } else if kind == "wxindex" || item.indexValue != nil || !(item.indexSeries ?? []).isEmpty {
            Button {
                handleTap(item)
            } label: {
                WxIndexResultCardView(item: item, highlightQuery: query)
            }
            .buttonStyle(.plain)
        } else if kind == "sticker" || kind == "stickers" {
            Button {
                activeSheet = .sticker(item)
            } label: {
                let urlStr = item.iconUrl ?? item.url
                HStack(spacing: 12) {
                    AsyncImage(url: URL(string: urlStr)) { phase in
                        if let img = phase.image {
                            img.resizable().scaledToFit()
                        } else {
                            Image(systemName: "face.smiling").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 78, height: 78)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(highlightedKeyword(item.title, keyword: query, color: wechatGreen))
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                        Text(AppLanguage.text("点击查看大图、保存或复制表情"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else if let biz = item.bizUsername, !biz.isEmpty,
                  (item.url.isEmpty || kind == "biz" || kind == "officialAccounts" || kind == "serviceAccount" || kind == "serviceAccounts") {
            NavigationLink {
                OfficialAccountProfileView(
                    bizUsername: biz,
                    displayTitle: item.title,
                    workspace: workspace,
                    store: store
                )
            } label: {
                GlobalSearchResultRowView(item: item, highlightQuery: query)
            }
        } else if kind == "channel" || kind == "channels" || kind == "finder" {
            SearchChannelCardView(
                item: item,
                highlightQuery: query,
                onOpenVideo: { handleTap(item) },
                onOpenCreator: {
                    if let creator = item.finderUsername, !creator.isEmpty {
                        activeSheet = .finderCreator(username: creator)
                    }
                }
            )
        } else if kind == "music" || kind == "audio" || kind == "ting" {
            let isThisTrack = tingPlayer.currentTrack?.title == item.title
                && (tingPlayer.currentTrack?.listenId == (item.listenId ?? item.url) || tingPlayer.currentTrack?.audioUrl == (item.audioUrl ?? item.url))
            Button {
                handleTap(item)
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        AsyncImage(url: URL(string: item.iconUrl ?? "")) { phase in
                            if let img = phase.image {
                                img.resizable().scaledToFill()
                            } else {
                                Image(systemName: kind == "audio" ? "headphones" : "music.note")
                                    .font(.title3)
                                    .foregroundStyle(.pink)
                            }
                        }
                        .frame(width: 52, height: 52)
                        .background(Color.pink.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        Image(systemName: (isThisTrack && tingPlayer.isPlaying) ? "pause.circle.fill" : "play.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white, wechatGreen)
                            .shadow(radius: 2)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(highlightedKeyword(item.title, keyword: query, color: wechatGreen))
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(item.tagLabel ?? (kind == "audio" ? AppLanguage.text("听一听") : AppLanguage.text("音乐")))
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.pink.opacity(0.14), in: Capsule())
                                .foregroundStyle(.pink)
                            Text(item.source)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let ms = item.durationMs, ms > 0 {
                                Text(formatDuration(seconds: ms / 1000))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    handleTap(item)
                } label: {
                    GlobalSearchResultRowView(item: item, highlightQuery: query)
                }
                .buttonStyle(.plain)

                if selectedVertical == .wiki || kind == "baike" || kind == "wiki" || kind == "article" || !item.summary.isEmpty {
                    let isSpeakingThis = speechNarrator.activeItemId == item.id
                    Button {
                        speechNarrator.toggleSpeak(item: item, workspace: workspace)
                    } label: {
                        HStack(spacing: 5) {
                            if speechNarrator.loadingItemId == item.id {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: isSpeakingThis ? "stop.circle.fill" : "speaker.wave.2.fill")
                                    .font(.caption)
                            }
                            Text(AppLanguage.text(isSpeakingThis ? "停止朗读" : "听摘要"))
                                .font(.caption2.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            (isSpeakingThis ? wechatGreen.opacity(0.16) : Color(.tertiarySystemFill)),
                            in: Capsule()
                        )
                        .foregroundStyle(isSpeakingThis ? wechatGreen : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func handleTap(_ item: GlobalSearchResultPayload) {
        let kind = item.itemType ?? item.category
        if kind == "favorite" || item.favoriteId != nil {
            favoritePreviewNotice = item
            return
        }
        if let fid = item.snsFeedId, !fid.isEmpty, workspace != nil {
            activeSheet = .momentDetail(postId: fid)
            return
        }
        if kind == "wxindex" || item.indexValue != nil || !(item.indexSeries ?? []).isEmpty {
            openOfficialWxIndexMiniProgram(keyword: sanitizedSearchText(item.title), pagePath: item.weappPath)
            return
        }
        if (item.weappAppId?.isEmpty == false || item.weappUsername?.isEmpty == false)
            && (kind == "weapp" || kind == "miniProgram" || kind == "shop" || kind == "service" || item.url.isEmpty) {
            let launch = MiniProgramLaunchInfo(
                appId: item.weappAppId ?? "",
                username: item.weappUsername,
                pagePath: item.weappPath,
                scene: 1005,
                title: sanitizedSearchText(item.title),
                sourceDisplayName: sanitizedSearchText(item.source),
                description: sanitizedSearchText(item.summary),
                iconUrl: item.iconUrl,
                webUrl: item.url.hasPrefix("http") ? item.url : nil
            )
            activeSheet = .miniProgram(launch)
            return
        }
        if kind == "music" || kind == "audio" || kind == "ting" {
            let lid = (item.listenId?.isEmpty == false ? item.listenId! : item.url)
            let audio = item.audioUrl ?? (item.url.hasPrefix("http") ? item.url : nil)
            if !lid.isEmpty || audio != nil {
                let track = TingTrackPayload(
                    listenId: lid,
                    title: sanitizedSearchText(item.title),
                    author: sanitizedSearchText(item.source),
                    coverUrl: item.iconUrl,
                    audioUrl: audio,
                    webUrl: item.url.hasPrefix("http") ? item.url : nil,
                    durationMs: item.durationMs ?? 0,
                    categoryId: nil,
                    sourceDesc: item.tagLabel
                )
                let queue = results
                    .filter { ($0.itemType ?? $0.category) == "music" || ($0.itemType ?? $0.category) == "audio" }
                    .map {
                        TingTrackPayload(
                            listenId: ($0.listenId?.isEmpty == false ? $0.listenId! : $0.url),
                            title: sanitizedSearchText($0.title),
                            author: sanitizedSearchText($0.source),
                            coverUrl: $0.iconUrl,
                            audioUrl: $0.audioUrl ?? ($0.url.hasPrefix("http") ? $0.url : nil),
                            webUrl: $0.url.hasPrefix("http") ? $0.url : nil,
                            durationMs: $0.durationMs ?? 0,
                            categoryId: nil
                        )
                    }
                tingPlayer.play(track: track, in: queue, workspace: workspace)
                return
            }
        }
        if let oid = item.finderObjectId, !oid.isEmpty {
            let feed = FinderFeedPayload(
                objectId: oid,
                nonceId: item.finderNonceId ?? "",
                username: item.finderUsername ?? "",
                nickname: sanitizedSearchText(item.source),
                description: sanitizedSearchText(item.title),
                coverUrl: item.iconUrl,
                mediaUrl: item.url.hasPrefix("http") ? item.url : nil,
                likeCount: item.likeCount ?? 0,
                commentCount: item.commentCount ?? 0,
                decodeKey: item.finderDecodeKey,
                durationSecs: item.durationSecs,
                avatarUrl: item.avatarUrl
            )
            activeSheet = .finderVideo(feed)
            return
        }
        if let url = URL(string: item.url), item.url.hasPrefix("http") {
            activeSheet = .web(url)
            return
        }
        if item.weappUsername != nil || item.weappAppId != nil || kind == "weapp" {
            weappInfoNotice = item
        }
    }

    private func submitQuery(_ term: String) {
        query = term
        searchFocused = false
        Task { await search(offset: 0) }
    }

    private func scheduleSuggest(query trimmed: String) {
        suggestTask?.cancel()
        let scope = (scopedVertical ?? selectedVertical).rawValue
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            guard let workspace, workspace.phase == .connected else { return }
            let res = await workspace.callMobileFeature("global_web_search", params: [
                "query": trimmed,
                "category": scope == "all" ? "suggest" : "suggest:\(scope)",
                "offset": 0,
            ])
            guard !Task.isCancelled, !hasSubmitted else { return }
            if case .success(let reply) = res {
                suggestions = reply.webSearch?.suggestions ?? []
                if results.isEmpty, let instant = reply.webSearch?.items, !instant.isEmpty {
                    if scope == "wxindex" {
                        results = instant.filter {
                            ($0.itemType == "wxindex" || $0.indexValue != nil || !($0.indexSeries ?? []).isEmpty)
                                && ($0.indexValue != nil || !($0.indexSeries ?? []).isEmpty)
                        }
                    } else {
                        results = instant
                    }
                }
            }
        }
    }

    private func loadGuide() async {
        guard let workspace, workspace.phase == .connected else { return }
        loadingGuide = true
        defer { loadingGuide = false }
        let res = await workspace.callMobileFeature("global_web_search", params: [
            "query": "",
            "category": "guide",
            "offset": 0,
        ])
        if case .success(let reply) = res {
            let sugs = reply.webSearch?.suggestions ?? []
            if !sugs.isEmpty {
                hotWords = sugs
            }
        }
    }

    private func search(offset: UInt32) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let workspace, workspace.phase == .connected else {
            errorMessage = AppLanguage.text("连接微信账号后可使用微信搜一搜。")
            return
        }
        suggestTask?.cancel()
        hasSubmitted = true
        if offset == 0 {
            searching = true
            momentsCursor = nil
            saveHistory(trimmed)
        } else {
            loadingMore = true
        }
        errorMessage = nil
        var params: [String: Any] = [
            "query": trimmed,
            "category": selectedVertical.rawValue,
            "offset": offset,
        ]
        if selectedVertical == .moments {
            if offset > 0, let momentsCursor, !momentsCursor.isEmpty {
                params["cursor"] = momentsCursor
            }
        }
        let res = await workspace.callMobileFeature("global_web_search", params: params)
        var localMomentItems: [GlobalSearchResultPayload] = []
        if selectedVertical == .moments && offset == 0 {
            localMomentItems = await searchLocalMoments(query: trimmed)
        }
        let localFavoriteItems: [GlobalSearchResultPayload] = (selectedVertical == .all && offset == 0)
            ? searchLocalFavorites(query: trimmed)
            : []
        searching = false
        loadingMore = false
        switch res {
        case .success(let reply):
            let serverItems = reply.webSearch?.items ?? []
            var combined = localMomentItems + localFavoriteItems
            for item in serverItems {
                if !combined.contains(where: {
                    $0.id == item.id || ($0.snsFeedId != nil && $0.snsFeedId == item.snsFeedId)
                }) {
                    combined.append(item)
                }
            }
            var filteredCombined: [GlobalSearchResultPayload]
            if selectedVertical == .moments {
                filteredCombined = filterMomentResults(combined)
                filteredCombined.sort { ($0.snsCreateTime ?? 0) > ($1.snsCreateTime ?? 0) }
            } else if selectedVertical == .wxIndex {
                filteredCombined = combined.filter {
                    ($0.itemType == "wxindex" || $0.indexValue != nil || !($0.indexSeries ?? []).isEmpty)
                        && ($0.indexValue != nil || !($0.indexSeries ?? []).isEmpty)
                }
            } else {
                filteredCombined = combined
            }
            if offset == 0 {
                results = filteredCombined
            } else {
                for item in filteredCombined where !results.contains(where: { $0.id == item.id }) {
                    results.append(item)
                }
            }
            suggestions = reply.webSearch?.suggestions ?? []
            relatedQueries = selectedVertical == .wxIndex ? [] : (reply.webSearch?.relatedQueries ?? [])
            nextOffset = selectedVertical == .wxIndex ? 0 : (reply.webSearch?.nextOffset ?? (offset + 10))
            hasMore = selectedVertical == .wxIndex ? false : (reply.webSearch?.hasMore ?? false)
            if selectedVertical == .moments {
                momentsCursor = reply.webSearch?.sessionBufferBase64
            }
            if results.isEmpty && suggestions.isEmpty && relatedQueries.isEmpty {
                errorMessage = AppLanguage.text("未找到相关结果")
            }
        case .failure(let err):
            if offset == 0 {
                if !localMomentItems.isEmpty {
                    results = filterMomentResults(localMomentItems)
                    errorMessage = nil
                } else if !localFavoriteItems.isEmpty {
                    results = localFavoriteItems
                    errorMessage = nil
                } else {
                    errorMessage = err.message
                }
            }
        }
    }

    private func filterMomentResults(_ items: [GlobalSearchResultPayload]) -> [GlobalSearchResultPayload] {
        let cutoff = momentsTimeScope.cutoffTimestamp
        return items.filter { item in
            let isMoment = !(item.snsFeedId ?? "").isEmpty || item.itemType == "moments"
            guard isMoment else { return false }
            if item.bizUsername != nil || item.weappUsername != nil || item.finderObjectId != nil || item.listenId != nil {
                return false
            }
            if let itemType = item.itemType, !itemType.isEmpty, itemType != "moments" {
                return false
            }
            if let cutoff, let ts = item.snsCreateTime, ts > 0 && ts < cutoff {
                return false
            }
            if let author = momentsAuthorFilter, !author.isEmpty {
                let pubMatch = item.snsPublisher?.caseInsensitiveCompare(author) == .orderedSame
                let srcMatch = item.source.localizedCaseInsensitiveContains(author)
                let contact = item.snsPublisher.flatMap { store?.snapshot.directory?.contacts[$0] }
                let remarkMatch = contact?.remark?.localizedCaseInsensitiveContains(author) == true
                let nickMatch = contact?.nickname?.localizedCaseInsensitiveContains(author) == true
                let prefMatch = contact?.preferredName.localizedCaseInsensitiveContains(author) == true
                if !pubMatch && !srcMatch && !remarkMatch && !nickMatch && !prefMatch { return false }
            }
            return true
        }
    }

    private func searchLocalFavorites(query trimmed: String) -> [GlobalSearchResultPayload] {
        guard let account = workspace?.account, !account.isEmpty,
              let snapshot = try? CloudFavoritesCache(account: account).load() else { return [] }
        return snapshot.favorites
            .filter { $0.matchesSearch(trimmed) }
            .prefix(20)
            .map { item in
                GlobalSearchResultPayload(
                    title: item.title.isEmpty ? item.typeTitle : item.title,
                    summary: item.displayPreview,
                    url: "",
                    source: "收藏 · \(item.typeTitle)",
                    category: "favorites",
                    itemType: "favorite",
                    publishTime: MomentDisplayPolicy.timestamp(item.updated),
                    favoriteId: item.id
                )
            }
    }

    private func searchLocalMoments(query trimmed: String) async -> [GlobalSearchResultPayload] {
        var posts: [MomentPost] = workspace?.momentsFeed.snapshot?.posts ?? []
        if let store, let workspace, !workspace.account.isEmpty,
           let rows = try? await store.retainedMoments() {
            var seen = Set(posts.map(\.id))
            for row in rows {
                if let record = try? JSONDecoder().decode(MomentArchiveRecord.self, from: row.value),
                   record.valid,
                   record.account == workspace.account,
                   let post = record.post,
                   seen.insert(post.id).inserted {
                    posts.append(post)
                }
            }
        }
        let lowered = trimmed.lowercased()
        let matched = posts.filter { post in
            if post.deleteAccepted == true || post.remoteDeleted == true { return false }
            let authorName = store?.currentTitle(.init(id: post.publisher, title: post.title, symbol: "person.fill", tint: 0, group: false)) ?? post.title
            if post.content.lowercased().contains(lowered)
                || authorName.lowercased().contains(lowered)
                || post.publisher.lowercased().contains(lowered)
                || (post.share?.title.lowercased().contains(lowered) == true)
                || (post.share?.subtitle?.lowercased().contains(lowered) == true)
                || (post.location?.displayLabel.lowercased().contains(lowered) == true)
                || post.comments.contains(where: { $0.content.lowercased().contains(lowered) }) {
                return true
            }
            return false
        }
        return matched
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(50)
            .map { post in
                let authorName = store?.currentTitle(.init(id: post.publisher, title: post.title, symbol: "person.fill", tint: 0, group: false)) ?? (post.title.isEmpty ? post.publisher : post.title)
                let titleText = !post.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? post.content
                    : (post.share?.title ?? "\(authorName) 的朋友圈")
                let summaryText = post.share?.title.isEmpty == false && post.share?.title != titleText
                    ? (post.share?.title ?? "")
                    : (post.location?.displayLabel ?? "")
                return GlobalSearchResultPayload(
                    title: titleText,
                    summary: summaryText,
                    url: post.share?.webURL ?? post.share?.publicURL ?? "",
                    source: authorName,
                    category: "moments",
                    iconUrl: nil,
                    itemType: "moments",
                    publishTime: MomentDisplayPolicy.timestamp(post.createdAt),
                    snsFeedId: post.id,
                    snsPublisher: post.publisher,
                    snsCreateTime: post.createdAt
                )
            }
    }

    private var momentsFilterBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(MomentsSearchTimeScope.allCases) { scope in
                        let selected = momentsTimeScope == scope
                        Button {
                            momentsTimeScope = scope
                            if hasSubmitted { Task { await search(offset: 0) } }
                        } label: {
                            Text(AppLanguage.text(String.LocalizationValue(scope.rawValue)))
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(selected ? wechatGreen.opacity(0.16) : Color(.tertiarySystemFill), in: Capsule())
                                .foregroundStyle(selected ? wechatGreen : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                    if let store {
                        let friends = store.chats.filter { !$0.group && !$0.id.hasPrefix("gh_") && !$0.isFileTransfer }.prefix(30)
                        Menu {
                            Button(AppLanguage.text("全部好友")) {
                                momentsAuthorFilter = nil
                                if hasSubmitted { Task { await search(offset: 0) } }
                            }
                            ForEach(Array(friends)) { friend in
                                Button(store.currentTitle(friend)) {
                                    momentsAuthorFilter = friend.id
                                    if hasSubmitted { Task { await search(offset: 0) } }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "person.crop.circle")
                                Text(momentsAuthorFilter.map { fid in
                                    store.chats.first(where: { $0.id == fid }).map { store.currentTitle($0) } ?? fid
                                } ?? AppLanguage.text("筛选好友"))
                            }
                            .font(.caption.weight(momentsAuthorFilter != nil ? .semibold : .regular))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(momentsAuthorFilter != nil ? wechatGreen.opacity(0.16) : Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(momentsAuthorFilter != nil ? wechatGreen : .primary)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var wxIndexQuickCard: some View {
        let hotTopics = ["AI", "新能源汽车", "旅游", "电影", "黄金", "演唱会"]
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(AppLanguage.text("微信指数 · 热度趋势分析"), systemImage: "chart.xyaxis.line")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(wechatGreen)
                Spacer()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(hotTopics, id: \.self) { topic in
                        Button {
                            selectedVertical = .wxIndex
                            scopedVertical = .wxIndex
                            submitQuery(topic)
                        } label: {
                            Text(topic)
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(wechatGreen.opacity(0.12), in: Capsule())
                                .foregroundStyle(wechatGreen)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Button {
                openOfficialWxIndexMiniProgram()
            } label: {
                Label(AppLanguage.text("进入微信指数小程序"), systemImage: "app.dashed")
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(wechatGreen, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
    }

    private func openOfficialWxIndexMiniProgram(keyword: String? = nil, pagePath: String? = nil) {
        var cleanKeyword = (keyword ?? query).trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" - 微信指数", "-微信指数", " 微信指数"] {
            if cleanKeyword.hasSuffix(suffix) {
                cleanKeyword = String(cleanKeyword.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        var resolvedPath = pagePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        while resolvedPath.hasPrefix("/") {
            resolvedPath.removeFirst()
        }
        var queryParams: [String: String] = [:]
        if resolvedPath.isEmpty {
            if !cleanKeyword.isEmpty {
                var allowed = CharacterSet.urlQueryAllowed
                allowed.remove(charactersIn: "&=+#")
                let encoded = cleanKeyword.addingPercentEncoding(withAllowedCharacters: allowed) ?? cleanKeyword
                resolvedPath = "page/detail/detail?q=\(encoded)"
                queryParams["q"] = cleanKeyword
            } else {
                resolvedPath = "page/index/index"
            }
        } else if !cleanKeyword.isEmpty && !resolvedPath.contains("q=") {
            queryParams["q"] = cleanKeyword
        }

        let launch = MiniProgramLaunchInfo(
            appId: "wxc026e7662ec26a3a",
            username: "gh_935b85261f35@app",
            pagePath: resolvedPath,
            query: queryParams,
            scene: 1005,
            title: AppLanguage.text("微信指数"),
            sourceDisplayName: AppLanguage.text("微信指数"),
            description: AppLanguage.text("微信官方热词趋势与传播热度分析"),
            webUrl: nil
        )
        activeSheet = .miniProgram(launch)
    }

    private func loadHistory() {
        history = UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? []
    }

    private func saveHistory(_ term: String) {
        var next = history.filter { $0 != term }
        next.insert(term, at: 0)
        if next.count > 16 {
            next = Array(next.prefix(16))
        }
        history = next
        UserDefaults.standard.set(next, forKey: Self.historyKey)
    }

    private func removeHistoryTerm(_ term: String) {
        history.removeAll { $0 == term }
        UserDefaults.standard.set(history, forKey: Self.historyKey)
    }
}

private func sanitizedSearchText(_ raw: String) -> String {
    raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        .replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'")
        .replacingOccurrences(of: "&nbsp;", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

private func highlightedKeyword(_ raw: String, keyword: String, color: Color) -> AttributedString {
    let clean = sanitizedSearchText(raw)
    var attributed = AttributedString(clean)
    attributed.foregroundColor = .primary
    let needle = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else { return attributed }
    var searchStart = attributed.startIndex
    while searchStart < attributed.endIndex,
          let range = attributed[searchStart..<attributed.endIndex].range(of: needle, options: [.caseInsensitive]) {
        attributed[range].foregroundColor = color
        searchStart = range.upperBound
    }
    return attributed
}

private func formatDuration(seconds: UInt32) -> String {
    let mins = seconds / 60
    let secs = seconds % 60
    return String(format: "%d:%02d", mins, secs)
}

@MainActor
private struct SearchChannelCardView: View {
    let item: GlobalSearchResultPayload
    let highlightQuery: String
    let onOpenVideo: () -> Void
    let onOpenCreator: () -> Void

    private let wechatGreen = Color(red: 0.03, green: 0.76, blue: 0.38)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onOpenVideo) {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        AsyncImage(url: URL(string: item.iconUrl ?? "")) { phase in
                            if let img = phase.image {
                                img.resizable().scaledToFill()
                            } else {
                                Color.black.opacity(0.08)
                                    .overlay {
                                        Image(systemName: "play.rectangle.fill")
                                            .font(.title2)
                                            .foregroundStyle(.orange)
                                    }
                            }
                        }
                        .frame(width: 92, height: 118)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        Image(systemName: "play.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.92), Color.black.opacity(0.45))

                        if let secs = item.durationSecs, secs > 0 {
                            VStack {
                                Spacer()
                                HStack {
                                    Spacer()
                                    Text(formatDuration(seconds: secs))
                                        .font(.caption2.monospacedDigit().weight(.medium))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                                .padding(5)
                            }
                        }
                    }
                    .frame(width: 92, height: 118)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(highlightedKeyword(item.title, keyword: highlightQuery, color: wechatGreen))
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(3)

                        HStack(spacing: 5) {
                            Text(AppLanguage.text("视频号"))
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                                .foregroundStyle(.orange)
                            if let likes = item.likeCount {
                                Label("\(likes)", systemImage: "heart")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let comments = item.commentCount {
                                Label("\(comments)", systemImage: "bubble.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 0)

                        Button(action: onOpenCreator) {
                            HStack(spacing: 6) {
                                if let av = item.avatarUrl, let avURL = URL(string: av) {
                                    AsyncImage(url: avURL) { phase in
                                        if let img = phase.image {
                                            img.resizable().scaledToFill()
                                        } else {
                                            Circle().fill(Color.orange.opacity(0.2))
                                        }
                                    }
                                    .frame(width: 20, height: 20)
                                    .clipShape(Circle())
                                }
                                Text(sanitizedSearchText(item.source))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
    }
}

@MainActor
private struct SearchStickerGridTile: View {
    let item: GlobalSearchResultPayload
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 4) {
                AsyncImage(url: URL(string: item.iconUrl ?? item.url)) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFit().padding(6)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text(sanitizedSearchText(item.title))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }
}

@MainActor
private struct SearchStickerPreviewSheet: View {
    let item: GlobalSearchResultPayload
    @Environment(\.dismiss) private var dismiss
    @State private var statusText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Spacer()
                AsyncImage(url: URL(string: item.url.isEmpty ? (item.iconUrl ?? "") : item.url)) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFit()
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: 220, maxHeight: 220)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Text(sanitizedSearchText(item.title))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                if let statusText {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                HStack(spacing: 12) {
                    Button {
                        Task { await copyOrSaveSticker(saveToAlbum: false) }
                    } label: {
                        Label(AppLanguage.text("复制表情"), systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        Task { await copyOrSaveSticker(saveToAlbum: true) }
                    } label: {
                        Label(AppLanguage.text("保存到相册"), systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.03, green: 0.76, blue: 0.38))
                }
                .padding(.horizontal, 24)
                Spacer()
            }
            .navigationTitle(AppLanguage.text("表情预览"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
            }
        }
    }

    private func copyOrSaveSticker(saveToAlbum: Bool) async {
        let urlStr = item.url.isEmpty ? (item.iconUrl ?? "") : item.url
        guard let url = URL(string: urlStr),
              let data = await BoundedRemoteImageFetcher.fetchData(from: url, maxBytes: 10 * 1024 * 1024),
              let image = BoundedRemoteImageFetcher.decodeDownsampledImage(from: data, maxPixelSize: 1024) else {
            statusText = AppLanguage.text("加载表情图片失败")
            return
        }
        if saveToAlbum {
            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
            statusText = AppLanguage.text("已保存到系统相册")
        } else {
            UIPasteboard.general.image = image
            statusText = AppLanguage.text("已复制到剪贴板，可在聊天框直接粘贴")
        }
    }
}

@MainActor
private struct GlobalSearchResultRowView: View {
    let item: GlobalSearchResultPayload
    var highlightQuery: String = ""

    private let wechatGreen = Color(red: 0.03, green: 0.76, blue: 0.38)

    private var kind: String { item.itemType ?? item.category }

    private var isAccountRow: Bool {
        kind == "biz" || kind == "officialAccounts" || kind == "serviceAccount" || kind == "serviceAccounts" || item.isServiceAccount == true
    }

    private var typeBadge: (label: String, color: Color)? {
        switch kind {
        case "serviceAccount", "serviceAccounts": return ("服务号", .blue)
        case "biz", "officialAccounts": return item.isServiceAccount == true ? ("服务号", .blue) : ("公众号", wechatGreen)
        case "weapp", "miniProgram": return ("小程序", .purple)
        case "channel", "channels", "finder": return ("视频号", .orange)
        case "wiki", "baike": return ("百科", .teal)
        case "qa", "wenda": return ("问答", .indigo)
        case "news": return ("资讯", .orange)
        case "shop", "goods": return ("商品", .orange)
        case "novel", "book": return ("读书", .brown)
        case "service", "services": return ("服务", .teal)
        case "moments": return ("朋友圈", Color(red: 0.34, green: 0.42, blue: 0.58))
        case "wxindex": return ("微信指数", wechatGreen)
        case "music", "audio", "ting": return ("音乐", .pink)
        case "article", "articles": return ("文章", wechatGreen)
        case "web": return ("网页", .cyan)
        default: return nil
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if isAccountRow || kind == "weapp" {
                accountOrWeappIcon
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(highlightedKeyword(item.title, keyword: highlightQuery, color: wechatGreen))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    if let price = item.priceText, !price.isEmpty {
                        Text(price)
                            .font(.subheadline.bold())
                            .foregroundStyle(.orange)
                    }
                }

                let cleanSummary = sanitizedSearchText(item.summary)
                if !cleanSummary.isEmpty {
                    Text(highlightedKeyword(cleanSummary, keyword: highlightQuery, color: wechatGreen))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(isAccountRow ? 2 : 3)
                }

                HStack(spacing: 6) {
                    if let badge = typeBadge {
                        Text(badge.label)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badge.color.opacity(0.14), in: Capsule())
                            .foregroundStyle(badge.color)
                    }
                    if let verified = item.verifiedInfo, !verified.isEmpty, verified != item.source {
                        Text(verified)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(sanitizedSearchText(item.source))
                            .font(.caption)
                            .foregroundStyle(.teal)
                            .lineLimit(1)
                    }
                    if let pub = item.publishTime, !pub.isEmpty {
                        Text("· \(pub)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !isAccountRow && kind != "weapp", let iconStr = item.iconUrl, let iconURL = URL(string: iconStr) {
                Spacer(minLength: 4)
                AsyncImage(url: iconURL) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        Image(systemName: "doc.text.magnifyingglass")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 78, height: 60)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if kind == "weapp" && (item.weappAppId != nil || item.weappUsername != nil) {
                Spacer(minLength: 4)
                Text(AppLanguage.text("打开"))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.purple.opacity(0.12), in: Capsule())
                    .foregroundStyle(.purple)
                    .frame(maxHeight: .infinity, alignment: .center)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var accountOrWeappIcon: some View {
        if let iconStr = item.iconUrl, let iconURL = URL(string: iconStr) {
            AsyncImage(url: iconURL) { phase in
                if let img = phase.image {
                    img.resizable().scaledToFill()
                } else {
                    Image(systemName: kind == "weapp" ? "app.dashed" : "person.crop.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 46, height: 46)
            .background(Color(.tertiarySystemFill))
            .clipShape(Circle())
        } else {
            Image(systemName: kind == "weapp" ? "app.dashed" : "newspaper.fill")
                .font(.title3)
                .foregroundStyle(kind == "weapp" ? Color.purple : wechatGreen)
                .frame(width: 46, height: 46)
                .background((kind == "weapp" ? Color.purple : wechatGreen).opacity(0.12), in: Circle())
        }
    }
}

@MainActor
struct OfficialAccountBottomMenuBar: View {
    let buttons: [BizMenuButtonPayload]
    let onSelect: (BizMenuButtonPayload) -> Void
    let onShowKeyboard: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(buttons.prefix(3).enumerated()), id: \.offset) { index, button in
                if index > 0 {
                    Divider()
                        .frame(height: 24)
                }
                if button.subButtons.isEmpty {
                    Button {
                        onSelect(button)
                    } label: {
                        Text(button.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Menu {
                        ForEach(Array(button.subButtons.enumerated()), id: \.offset) { _, sub in
                            Button(sub.name) {
                                onSelect(sub)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "line.3.horizontal")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(button.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            Divider()
                .frame(height: 24)
            Button(action: onShowKeyboard) {
                Image(systemName: "keyboard")
                    .font(.body)
                    .foregroundStyle(.primary)
                    .frame(width: 48, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLanguage.text("切换到输入键盘"))
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

// MARK: - 小程序客服独立会话盒 & 服务通知拒收管理

@MainActor
@Observable
final class ServiceNotificationRejectManager {
    static let shared = ServiceNotificationRejectManager()

    private static let storageKey = "litetalk.service_notification.rejected_senders"

    var rejectedSenders: Set<String>

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.storageKey) ?? []
        self.rejectedSenders = Set(saved.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    func isRejected(_ username: String) -> Bool {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return rejectedSenders.contains(trimmed)
    }

    func setRejected(_ username: String, rejected: Bool, workspace: NativeWorkspace?) async -> Result<Void, MobileFeatureError> {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.init(message: AppLanguage.text("无效的账号标识")))
        }
        if let workspace {
            let reply = await workspace.callSubscribeMsg(action: "set", bizUsername: trimmed, isOpen: !rejected)
            switch reply {
            case .success:
                updateLocal(trimmed, rejected: rejected)
                return .success(())
            case .failure(let err):
                return .failure(err)
            }
        } else {
            updateLocal(trimmed, rejected: rejected)
            return .success(())
        }
    }

    func updateLocal(_ username: String, rejected: Bool) {
        if rejected {
            rejectedSenders.insert(username)
        } else {
            rejectedSenders.remove(username)
        }
        UserDefaults.standard.set(rejectedSenders.sorted(), forKey: Self.storageKey)
    }
}

@MainActor
struct MiniProgramServiceBoxView: View {
    let workspace: NativeWorkspace
    let store: DemoStore
    var onSelectPeer: ((String) -> Void)?

    @State private var searchText = ""
    @State private var independentReceiveEnabled: Bool = UserDefaults.standard.object(forKey: "litetalk.miniprogram.kefu.independentReceive") as? Bool ?? true
    @State private var showRejectManager = false

    init(workspace: NativeWorkspace, store: DemoStore, onSelectPeer: ((String) -> Void)? = nil) {
        self.workspace = workspace
        self.store = store
        self.onSelectPeer = onSelectPeer
    }

    private func isMiniProgramServiceChat(_ chat: Chat) -> Bool {
        let id = chat.id.lowercased()
        if store.isContactRemoved(chat.id) { return false }
        if id.hasSuffix("@app") { return true }
        if id == "appbrandcustomerservicemsg" || id == "wa_app_kefu_message" { return true }
        if id.contains("customerservicemsg") || id.contains("appbrand") { return true }
        return false
    }

    private var filteredChats: [(chat: Chat, latest: ChatMessage?)] {
        let listing = store.conversationListing("", categories: [])
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = store.chats
            .filter { isMiniProgramServiceChat($0) }
            .map { chat -> (chat: Chat, latest: ChatMessage?) in
                (chat, listing.latest[chat.id])
            }
            .sorted { lhs, rhs in
                let lDate = lhs.latest?.date ?? .distantPast
                let rDate = rhs.latest?.date ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.chat.id < rhs.chat.id
            }

        guard !term.isEmpty else { return matched }
        return matched.filter { entry in
            let title = store.currentTitle(entry.chat)
            if title.localizedStandardContains(term) || entry.chat.id.localizedStandardContains(term) {
                return true
            }
            if let latest = entry.latest, store.displayBody(latest).localizedStandardContains(term) {
                return true
            }
            return false
        }
    }

    var body: some View {
        let rows = filteredChats
        let totalUnread = rows.reduce(0) { $0 + store.unread(in: $1.chat.id) }

        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "headphones.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppLanguage.text("小程序客服独立会话盒"))
                                .font(.subheadline.weight(.semibold))
                            Text(AppLanguage.text("聚合所有小程序 @app 客服消息，与普通好友消息分开接收与管理。"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $independentReceiveEnabled) {
                        Text(AppLanguage.text("独立接收小程序客服消息"))
                            .font(.subheadline)
                    }
                    .onChange(of: independentReceiveEnabled) { _, newValue in
                        UserDefaults.standard.set(newValue, forKey: "litetalk.miniprogram.kefu.independentReceive")
                    }

                    Button {
                        showRejectManager = true
                    } label: {
                        HStack {
                            Label(AppLanguage.text("服务通知拒收管理"), systemImage: "bell.slash")
                                .font(.subheadline)
                            Spacer()
                            let rejectedCount = ServiceNotificationRejectManager.shared.rejectedSenders.count
                            if rejectedCount > 0 {
                                Text(AppLanguage.text("已拒收 \(rejectedCount) 个"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                if rows.isEmpty {
                    ContentUnavailableView(
                        AppLanguage.text("暂无小程序客服会话"),
                        systemImage: "headphones",
                        description: Text(AppLanguage.text("向小程序发起客服咨询或收到 @app 客服回复后，将在此聚合显示。"))
                    )
                    .padding(.vertical, 16)
                } else {
                    ForEach(rows, id: \.chat.id) { entry in
                        serviceChatRow(entry.chat, latest: entry.latest)
                    }
                }
            } header: {
                HStack {
                    Text(AppLanguage.text("客服会话"))
                    Spacer()
                    if totalUnread > 0 {
                        Text(AppLanguage.text("\(totalUnread) 条未读"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: Text(AppLanguage.text("搜索小程序客服会话")))
        .navigationTitle(AppLanguage.text("小程序客服消息"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if totalUnread > 0 {
                    Button(AppLanguage.text("全部已读")) {
                        for item in rows where store.unread(in: item.chat.id) > 0 {
                            store.markRead(item.chat.id, queueSync: true)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showRejectManager) {
            NavigationStack {
                ServiceNotificationManageSheet(workspace: workspace, store: store)
            }
        }
    }

    @ViewBuilder
    private func serviceChatRow(_ chat: Chat, latest: ChatMessage?) -> some View {
        let unread = store.unread(in: chat.id)
        let title = store.currentTitle(chat)
        let rowContent = HStack(spacing: 12) {
            Avatar(chat: chat, size: 46, store: store, workspace: workspace)
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Text(unread > 99 ? "99+" : "\(unread)")
                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, unread > 9 ? 5 : 0)
                            .frame(minWidth: 18, minHeight: 18)
                            .background(Color.red, in: Capsule())
                            .offset(x: 5, y: -5)
                    }
                }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(AppLanguage.text("客服"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.teal)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.teal.opacity(0.12), in: Capsule())
                    Spacer()
                    if let date = latest?.date {
                        Text(date, style: .time)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if let latest {
                    Text(store.displayBody(latest))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(chat.id)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 3)

        if let onSelectPeer {
            Button {
                onSelectPeer(chat.id)
            } label: {
                rowContent
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink {
                Conversation(chat: chat, store: store, native: workspace)
            } label: {
                rowContent
            }
        }
    }
}

@MainActor
struct ServiceNotificationManageSheet: View {
    let workspace: NativeWorkspace
    let store: DemoStore

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var customUsername = ""
    @State private var busyAccount: String?
    @State private var loadingStatusFor: String?
    @State private var serverStatusByAccount: [String: SubscribeMsgReplyPayload] = [:]
    @State private var statusNotice: String?

    private var rejectManager = ServiceNotificationRejectManager.shared

    init(workspace: NativeWorkspace, store: DemoStore) {
        self.workspace = workspace
        self.store = store
    }

    private struct ServiceSenderItem: Identifiable, Hashable {
        let username: String
        let displayName: String
        let sourceHint: String
        var id: String { username }
    }

    private var senderItems: [ServiceSenderItem] {
        var map: [String: ServiceSenderItem] = [:]
        let holderIDs: Set<String> = [
            "notifymessage", "notification_messages",
            "brandsessionholder", "brandservicesessionholder",
            "service_officialaccounts", "appbrandcustomerservicemsg",
            "wa_app_kefu_message",
        ]

        for chat in store.chats {
            let id = chat.id
            guard !holderIDs.contains(id) else { continue }
            let box = store.conversationBox(for: id)
            let isService = box == .serviceNotices
                || id.hasSuffix("@app")
                || id.hasPrefix("gh_")
                || store.snapshot.directory?.contacts[id]?.businessKind == .service
            if isService {
                let title = store.currentTitle(chat)
                map[id] = ServiceSenderItem(
                    username: id,
                    displayName: title.isEmpty ? id : title,
                    sourceHint: id.hasSuffix("@app") ? AppLanguage.text("小程序") : AppLanguage.text("服务号")
                )
            }
        }

        let noticeThreadIDs: Set<String> = ["notifymessage", "notification_messages", "service_officialaccounts", "brandservicesessionholder"]
        for row in store.snapshot.messages where noticeThreadIDs.contains(row.threadID) {
            if let mpUser = row.applicationMessage?.miniProgram?.username?.trimmingCharacters(in: .whitespacesAndNewlines),
               !mpUser.isEmpty, map[mpUser] == nil {
                let title = row.applicationMessage?.miniProgram?.sourceDisplayName
                    ?? store.snapshot.directory?.contacts[mpUser]?.displayName
                    ?? mpUser
                map[mpUser] = ServiceSenderItem(username: mpUser, displayName: title, sourceHint: AppLanguage.text("服务通知"))
            }
            if let richUser = row.applicationMessage?.richCard?.weappUsername?.trimmingCharacters(in: .whitespacesAndNewlines),
               !richUser.isEmpty, map[richUser] == nil {
                let title = row.applicationMessage?.richCard?.source
                    ?? store.snapshot.directory?.contacts[richUser]?.displayName
                    ?? richUser
                map[richUser] = ServiceSenderItem(username: richUser, displayName: title, sourceHint: AppLanguage.text("服务通知"))
            }
            if let sender = row.groupSenderID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !sender.isEmpty, !holderIDs.contains(sender), map[sender] == nil {
                let title = store.snapshot.directory?.contacts[sender]?.displayName ?? sender
                map[sender] = ServiceSenderItem(username: sender, displayName: title, sourceHint: AppLanguage.text("服务通知"))
            }
        }

        for rejected in rejectManager.rejectedSenders where map[rejected] == nil {
            let title = store.snapshot.directory?.contacts[rejected]?.displayName ?? rejected
            map[rejected] = ServiceSenderItem(username: rejected, displayName: title, sourceHint: AppLanguage.text("已拒收"))
        }

        let all = map.values.sorted { lhs, rhs in
            let lRej = rejectManager.isRejected(lhs.username)
            let rRej = rejectManager.isRejected(rhs.username)
            if lRej != rRej { return lRej && !rRej }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return all }
        return all.filter {
            $0.displayName.localizedStandardContains(term) || $0.username.localizedStandardContains(term)
        }
    }

    var body: some View {
        let items = senderItems
        List {
            Section {
                HStack(spacing: 8) {
                    TextField(AppLanguage.text("输入账号 ID（如 gh_xxx 或 xxx@app）"), text: $customUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(AppLanguage.text("查询/拒收")) {
                        let target = customUsername.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !target.isEmpty else { return }
                        customUsername = ""
                        Task {
                            await queryServerTemplates(for: target)
                            _ = await rejectManager.setRejected(target, rejected: true, workspace: workspace.phase == .connected ? workspace : nil)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(customUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text(AppLanguage.text("添加管理账号"))
            } footer: {
                Text(AppLanguage.text("关闭接收将调用微信订阅消息开关并记入本地拒收列表；拒收后不再提醒该账号的服务通知。"))
            }

            if let statusNotice {
                Section {
                    Text(statusNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                if items.isEmpty {
                    ContentUnavailableView(
                        AppLanguage.text("暂无可管理的服务通知账号"),
                        systemImage: "bell.badge",
                        description: Text(AppLanguage.text("收到服务号、小程序通知或在上方输入账号 ID 后可在此设置接收或拒收。"))
                    )
                    .padding(.vertical, 12)
                } else {
                    ForEach(items) { item in
                        accountRow(item)
                    }
                }
            } header: {
                Text(AppLanguage.text("通知账号（\(items.count)）"))
            }
        }
        .searchable(text: $searchText, prompt: Text(AppLanguage.text("筛选账号名称或 ID")))
        .navigationTitle(AppLanguage.text("服务通知拒收管理"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(AppLanguage.text("关闭")) { dismiss() }
            }
        }
    }

    @ViewBuilder
    private func accountRow(_ item: ServiceSenderItem) -> some View {
        let rejected = rejectManager.isRejected(item.username)
        let serverInfo = serverStatusByAccount[item.username]

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.displayName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(item.sourceHint)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    Text(item.username)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if busyAccount == item.username {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        Task { await toggleReject(item.username, toRejected: !rejected) }
                    } label: {
                        Text(AppLanguage.text(rejected ? "恢复接收" : "拒收通知"))
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(rejected ? .teal : .red)
                }
            }

            HStack(spacing: 10) {
                Label(
                    AppLanguage.text(rejected ? "已拒收此账号通知" : "正常接收通知"),
                    systemImage: rejected ? "bell.slash.fill" : "bell.fill"
                )
                .font(.caption)
                .foregroundStyle(rejected ? .red : .teal)

                Spacer()

                Button {
                    Task { await queryServerTemplates(for: item.username) }
                } label: {
                    if loadingStatusFor == item.username {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(AppLanguage.text("查询模板状态"))
                            .font(.caption)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(workspace.phase != .connected || loadingStatusFor != nil)
            }

            if let serverInfo {
                VStack(alignment: .leading, spacing: 4) {
                    Text(AppLanguage.text("服务端订阅总开关：\(serverInfo.isOpen ? "已开启" : "已关闭")（模板 \(serverInfo.items.count) 项）"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(serverInfo.items) { tmpl in
                        HStack(spacing: 6) {
                            Image(systemName: tmpl.isOpen && !tmpl.isBan ? "checkmark.circle.fill" : "xmark.circle")
                                .font(.caption2)
                                .foregroundStyle(tmpl.isOpen && !tmpl.isBan ? .green : .secondary)
                            Text(tmpl.title.isEmpty ? tmpl.templateId : tmpl.title)
                                .font(.caption2)
                                .lineLimit(1)
                            Spacer()
                            if tmpl.isBan {
                                Text(AppLanguage.text("已封禁"))
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                }
                .padding(8)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(.vertical, 4)
    }

    private func toggleReject(_ username: String, toRejected: Bool) async {
        busyAccount = username
        defer { busyAccount = nil }
        let res = await rejectManager.setRejected(
            username,
            rejected: toRejected,
            workspace: workspace.phase == .connected ? workspace : nil
        )
        switch res {
        case .success:
            statusNotice = AppLanguage.text(toRejected ? "已拒收「\(username)」的服务通知" : "已恢复接收「\(username)」的服务通知")
            if workspace.phase == .connected {
                await queryServerTemplates(for: username)
            }
        case .failure(let err):
            rejectManager.updateLocal(username, rejected: toRejected)
            statusNotice = AppLanguage.text("已本地\(toRejected ? "拒收" : "恢复")，服务端同步提示：\(err.message)")
        }
    }

    private func queryServerTemplates(for username: String) async {
        guard workspace.phase == .connected else { return }
        loadingStatusFor = username
        defer { loadingStatusFor = nil }
        switch await workspace.callSubscribeMsg(action: "get", bizUsername: username) {
        case .success(let payload):
            serverStatusByAccount[username] = payload
            if !payload.isOpen {
                rejectManager.updateLocal(username, rejected: true)
            }
        case .failure(let err):
            statusNotice = err.message
        }
    }
}

// MARK: - 发票抬头管理

@MainActor
struct MyInvoiceTitlesPanel: View {
    let workspace: NativeWorkspace?

    @State private var items: [InvoiceTitleItemPayload] = []
    @State private var loading = false
    @State private var notice: String?
    @State private var editingItem: InvoiceTitleDraft?
    @State private var selectedDetail: InvoiceTitleItemPayload?

    private static let cacheKey = "litetalk.invoice_titles.cache"

    init(workspace: NativeWorkspace?) {
        self.workspace = workspace
    }

    var body: some View {
        List {
            if loading && items.isEmpty {
                HStack {
                    Spacer()
                    ProgressView(AppLanguage.text("正在加载发票抬头…"))
                    Spacer()
                }
                .padding(.vertical, 20)
            } else if items.isEmpty {
                ContentUnavailableView(
                    AppLanguage.text("暂无发票抬头"),
                    systemImage: "doc.text.viewfinder",
                    description: Text(AppLanguage.text("点击右上角“+”新增单位或个人发票抬头，支持一键复制与生成开票二维码。"))
                )
                .padding(.vertical, 20)
            } else {
                ForEach(items) { item in
                    Button {
                        selectedDetail = item
                    } label: {
                        invoiceRow(item)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            Task { await deleteItem(item) }
                        } label: {
                            Label(AppLanguage.text("删除"), systemImage: "trash")
                        }
                        Button {
                            editingItem = InvoiceTitleDraft(item: item)
                        } label: {
                            Label(AppLanguage.text("编辑"), systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                }
            }

            if let notice {
                Section {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(AppLanguage.text("我的发票抬头"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task { await reloadList() }
                } label: {
                    if loading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                }
                Button {
                    editingItem = InvoiceTitleDraft()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(AppLanguage.text("新增发票抬头"))
            }
        }
        .refreshable {
            await reloadList()
        }
        .task {
            loadLocalCache()
            await reloadList()
        }
        .sheet(item: $editingItem) { draft in
            InvoiceTitleEditorSheet(draft: draft) { savedItem in
                await saveItem(savedItem)
            }
        }
        .sheet(item: $selectedDetail) { detail in
            InvoiceTitleDetailSheet(
                item: detail,
                onEdit: {
                    selectedDetail = nil
                    editingItem = InvoiceTitleDraft(item: detail)
                }
            )
        }
    }

    private func invoiceRow(_ item: InvoiceTitleItemPayload) -> some View {
        let isPersonal = InvoiceTitleDraft.isPersonalType(item.titleType)
        return HStack(spacing: 12) {
            Image(systemName: isPersonal ? "person.text.rectangle.fill" : "building.2.fill")
                .font(.title3)
                .foregroundStyle(isPersonal ? .teal : .blue)
                .frame(width: 36, height: 36)
                .background((isPersonal ? Color.teal : Color.blue).opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(AppLanguage.text(isPersonal ? "个人" : "单位"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(isPersonal ? .teal : .blue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background((isPersonal ? Color.teal : Color.blue).opacity(0.12), in: Capsule())
                }
                if !item.taxNumber.isEmpty {
                    Text("税号：\(item.taxNumber)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !item.email.isEmpty {
                    Text(item.email)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Image(systemName: "qrcode")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func loadLocalCache() {
        guard let data = UserDefaults.standard.data(forKey: Self.cacheKey),
              let cached = try? JSONDecoder().decode([InvoiceTitleItemPayload].self, from: data) else {
            return
        }
        items = cached
    }

    private func persistLocalCache(_ list: [InvoiceTitleItemPayload]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        }
    }

    private func reloadList() async {
        guard let workspace, workspace.phase == .connected else { return }
        loading = true
        defer { loading = false }
        switch await workspace.callInvoiceTitle(action: "list") {
        case .success(let reply):
            let localOnly = items.filter { local in
                local.id >= 1_000_000_000 && !reply.items.contains(where: { $0.title == local.title && $0.taxNumber == local.taxNumber })
            }
            let merged = reply.items + localOnly
            items = merged
            persistLocalCache(merged)
            notice = nil
        case .failure(let err):
            if items.isEmpty {
                notice = AppLanguage.text("暂未同步到微信云端抬头，当前使用本地缓存（\(err.message)）")
            }
        }
    }

    private func saveItem(_ item: InvoiceTitleItemPayload) async -> String? {
        var resolved = item
        if resolved.id == 0 {
            resolved.id = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)) | 0x4000_0000
        }

        if let workspace, workspace.phase == .connected {
            let serverPayload = InvoiceTitleItemPayload(
                id: item.id >= 1_000_000_000 ? 0 : item.id,
                titleType: item.titleType,
                title: item.title,
                taxNumber: item.taxNumber,
                companyAddress: item.companyAddress,
                telephone: item.telephone,
                bankName: item.bankName,
                bankAccount: item.bankAccount,
                email: item.email
            )
            switch await workspace.callInvoiceTitle(action: "save", item: serverPayload) {
            case .success:
                upsertLocal(resolved)
                await reloadList()
                notice = AppLanguage.text("已保存并同步到微信发票抬头")
                return nil
            case .failure(let err):
                upsertLocal(resolved)
                notice = AppLanguage.text("已保存到本地抬头缓存（云端同步提示：\(err.message)）")
                return nil
            }
        } else {
            upsertLocal(resolved)
            notice = AppLanguage.text("未连接微信账号，已保存到本地缓存")
            return nil
        }
    }

    private func upsertLocal(_ item: InvoiceTitleItemPayload) {
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx] = item
        } else {
            items.insert(item, at: 0)
        }
        persistLocalCache(items)
    }

    private func deleteItem(_ item: InvoiceTitleItemPayload) async {
        items.removeAll { $0.id == item.id }
        persistLocalCache(items)
        if let workspace, workspace.phase == .connected, item.id != 0, item.id < 1_000_000_000 {
            switch await workspace.callInvoiceTitle(action: "delete", groupId: item.id) {
            case .success:
                notice = AppLanguage.text("已删除发票抬头")
            case .failure(let err):
                notice = AppLanguage.text("已从本地删除（云端删除提示：\(err.message)）")
            }
        }
    }
}

private struct InvoiceTitleDraft: Identifiable {
    let id = UUID()
    var itemId: UInt32
    var isPersonal: Bool
    var title: String
    var taxNumber: String
    var companyAddress: String
    var telephone: String
    var bankName: String
    var bankAccount: String
    var email: String

    init() {
        self.itemId = 0
        self.isPersonal = false
        self.title = ""
        self.taxNumber = ""
        self.companyAddress = ""
        self.telephone = ""
        self.bankName = ""
        self.bankAccount = ""
        self.email = ""
    }

    init(item: InvoiceTitleItemPayload) {
        self.itemId = item.id
        self.isPersonal = Self.isPersonalType(item.titleType)
        self.title = item.title
        self.taxNumber = item.taxNumber
        self.companyAddress = item.companyAddress
        self.telephone = item.telephone
        self.bankName = item.bankName
        self.bankAccount = item.bankAccount
        self.email = item.email
    }

    static func isPersonalType(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "1" || lower == "personal" || lower == "个人"
    }

    func toPayload() -> InvoiceTitleItemPayload {
        InvoiceTitleItemPayload(
            id: itemId,
            titleType: isPersonal ? "1" : "0",
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            taxNumber: taxNumber.trimmingCharacters(in: .whitespacesAndNewlines),
            companyAddress: companyAddress.trimmingCharacters(in: .whitespacesAndNewlines),
            telephone: telephone.trimmingCharacters(in: .whitespacesAndNewlines),
            bankName: bankName.trimmingCharacters(in: .whitespacesAndNewlines),
            bankAccount: bankAccount.trimmingCharacters(in: .whitespacesAndNewlines),
            email: email.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

@MainActor
private struct InvoiceTitleEditorSheet: View {
    @State var draft: InvoiceTitleDraft
    let onSave: (InvoiceTitleItemPayload) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(AppLanguage.text("抬头类型")) {
                    Picker(AppLanguage.text("类型"), selection: $draft.isPersonal) {
                        Text(AppLanguage.text("单位")).tag(false)
                        Text(AppLanguage.text("个人")).tag(true)
                    }
                    .pickerStyle(.segmented)
                }

                Section(AppLanguage.text("基本信息")) {
                    TextField(AppLanguage.text(draft.isPersonal ? "姓名 / 个人抬头（必填）" : "企业名称（必填）"), text: $draft.title)
                    if !draft.isPersonal {
                        TextField(AppLanguage.text("纳税人识别号（税号）"), text: $draft.taxNumber)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                    }
                }

                if !draft.isPersonal {
                    Section(AppLanguage.text("单位开票详情")) {
                        TextField(AppLanguage.text("单位地址"), text: $draft.companyAddress)
                        TextField(AppLanguage.text("电话号码"), text: $draft.telephone)
                            .keyboardType(.phonePad)
                        TextField(AppLanguage.text("开户银行"), text: $draft.bankName)
                        TextField(AppLanguage.text("银行账号"), text: $draft.bankAccount)
                            .keyboardType(.numbersAndPunctuation)
                    }
                }

                Section(AppLanguage.text("收票联系")) {
                    TextField(AppLanguage.text("电子邮箱"), text: $draft.email)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(AppLanguage.text(draft.itemId == 0 ? "新增发票抬头" : "编辑发票抬头"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLanguage.text("保存")) {
                        Task {
                            saving = true
                            errorMessage = await onSave(draft.toPayload())
                            saving = false
                            if errorMessage == nil {
                                dismiss()
                            }
                        }
                    }
                    .disabled(saving || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

@MainActor
private struct InvoiceTitleDetailSheet: View {
    let item: InvoiceTitleItemPayload
    let onEdit: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var copiedFeedback = false

    private var isPersonal: Bool {
        InvoiceTitleDraft.isPersonalType(item.titleType)
    }

    private var formattedInvoiceText: String {
        var lines: [String] = []
        lines.append("抬头类型：\(isPersonal ? "个人" : "单位")")
        lines.append("抬头名称：\(item.title)")
        if !item.taxNumber.isEmpty { lines.append("税号：\(item.taxNumber)") }
        if !item.companyAddress.isEmpty { lines.append("单位地址：\(item.companyAddress)") }
        if !item.telephone.isEmpty { lines.append("电话号码：\(item.telephone)") }
        if !item.bankName.isEmpty { lines.append("开户银行：\(item.bankName)") }
        if !item.bankAccount.isEmpty { lines.append("银行账号：\(item.bankAccount)") }
        if !item.email.isEmpty { lines.append("电子邮箱：\(item.email)") }
        return lines.joined(separator: "\n")
    }

    private var qrPayloadString: String {
        let addrTel = [item.companyAddress, item.telephone].filter { !$0.isEmpty }.joined(separator: " ")
        let bankInfo = [item.bankName, item.bankAccount].filter { !$0.isEmpty }.joined(separator: " ")
        var parts: [String] = ["名称：\(item.title)"]
        if !item.taxNumber.isEmpty { parts.append("税号：\(item.taxNumber)") }
        if !addrTel.isEmpty { parts.append("地址电话：\(addrTel)") }
        if !bankInfo.isEmpty { parts.append("开户行及账号：\(bankInfo)") }
        if !item.email.isEmpty { parts.append("邮箱：\(item.email)") }
        return parts.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 12) {
                        if let qrImage = generateQRCode(from: qrPayloadString) {
                            Image(uiImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 196, height: 196)
                                .padding(12)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                        }
                        Text(AppLanguage.text("开票时出示此二维码，商家扫码即可自动填入抬头"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }

                Section(AppLanguage.text("抬头信息")) {
                    LabeledContent(AppLanguage.text("类型"), value: AppLanguage.text(isPersonal ? "个人" : "单位"))
                    LabeledContent(AppLanguage.text("名称"), value: item.title)
                    if !item.taxNumber.isEmpty {
                        LabeledContent(AppLanguage.text("税号"), value: item.taxNumber)
                    }
                    if !item.companyAddress.isEmpty {
                        LabeledContent(AppLanguage.text("单位地址"), value: item.companyAddress)
                    }
                    if !item.telephone.isEmpty {
                        LabeledContent(AppLanguage.text("电话号码"), value: item.telephone)
                    }
                    if !item.bankName.isEmpty {
                        LabeledContent(AppLanguage.text("开户银行"), value: item.bankName)
                    }
                    if !item.bankAccount.isEmpty {
                        LabeledContent(AppLanguage.text("银行账号"), value: item.bankAccount)
                    }
                    if !item.email.isEmpty {
                        LabeledContent(AppLanguage.text("电子邮箱"), value: item.email)
                    }
                }

                Section {
                    Button {
                        UIPasteboard.general.string = formattedInvoiceText
                        copiedFeedback = true
                    } label: {
                        HStack {
                            Spacer()
                            Label(
                                AppLanguage.text(copiedFeedback ? "已复制完整开票文本" : "一键复制完整开票文本"),
                                systemImage: copiedFeedback ? "checkmark.circle.fill" : "doc.on.doc"
                            )
                            .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                    .tint(copiedFeedback ? .green : .accentColor)
                }
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLanguage.text("编辑")) { onEdit() }
                }
            }
        }
    }

    private func generateQRCode(from text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - 搜一搜朋友圈结果行 & 微信指数卡片 & 页面设置

private struct SearchMomentResultRowView: View {
    let item: GlobalSearchResultPayload
    let highlightQuery: String
    let store: DemoStore?
    let workspace: NativeWorkspace?

    private var publisherName: String {
        if let pub = item.snsPublisher, !pub.isEmpty,
           let contact = store?.snapshot.directory?.contacts[pub] {
            if let r = contact.remark?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty {
                return r
            }
            if let n = contact.nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
                return n
            }
            let p = contact.preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !p.isEmpty, p != pub {
                return p
            }
        }
        let s = sanitizedSearchText(item.source)
        if !s.isEmpty { return s }
        if let pub = item.snsPublisher, !pub.isEmpty { return pub }
        return String(localized: "微信好友")
    }

    private var bodyText: String {
        let primary = sanitizedSearchText(item.summary.isEmpty ? item.title : item.summary)
        return primary.isEmpty ? sanitizedSearchText(item.title) : primary
    }

    private var formattedTime: String {
        if let ts = item.snsCreateTime, ts > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(ts))
            let fmt = DateFormatter()
            fmt.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "yyyy-MM-dd HH:mm"
            return fmt.string(from: date)
        }
        return sanitizedSearchText(item.publishTime ?? "")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Avatar(
                chat: .init(
                    id: item.snsPublisher ?? "",
                    title: publisherName,
                    symbol: "person.fill",
                    tint: 0,
                    group: false
                ),
                size: 42,
                store: store,
                workspace: workspace
            )

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(publisherName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    if !formattedTime.isEmpty {
                        Text(formattedTime)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if !bodyText.isEmpty {
                    Text(highlightedKeyword(
                        bodyText,
                        keyword: highlightQuery,
                        color: Color(red: 0.03, green: 0.76, blue: 0.38)
                    ))
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                }

                if let thumb = item.iconUrl, !thumb.isEmpty, let url = URL(string: thumb) {
                    AsyncImage(url: url) { phase in
                        if let img = phase.image {
                            img.resizable()
                                .scaledToFill()
                                .frame(width: 88, height: 88)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.caption2)
                        .foregroundStyle(Color(red: 0.03, green: 0.76, blue: 0.38))
                    Text(AppLanguage.text(item.snsFeedId?.isEmpty == false ? "朋友圈 · 点击查看原动态" : "朋友圈"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 6)
    }
}

private struct WxIndexResultCardView: View {
    let item: GlobalSearchResultPayload
    let highlightQuery: String

    private let wechatGreen = Color(red: 0.03, green: 0.76, blue: 0.38)
    private let wechatRed = Color(red: 0.98, green: 0.32, blue: 0.32)

    private var displayTitle: String {
        let raw = sanitizedSearchText(item.title)
        let base = raw.isEmpty ? sanitizedSearchText(highlightQuery) : raw
        if base.isEmpty { return AppLanguage.text("微信指数") }
        if base.contains("微信指数") { return base }
        return "\(base) - \(AppLanguage.text("微信指数"))"
    }

    private var formattedIndexValue: String {
        guard let val = item.indexValue ?? item.indexSeries?.last else { return "--" }
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        return nf.string(from: NSNumber(value: val)) ?? "\(val)"
    }

    private var dateLabel: String {
        if let label = item.indexDateLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        if let lastTs = item.indexTimestamps?.last, lastTs > 0 {
            let dt = Date(timeIntervalSince1970: TimeInterval(lastTs))
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
            let m = cal.component(.month, from: dt)
            let d = cal.component(.day, from: dt)
            return "\(m)月\(d)日指数"
        }
        if let time = item.publishTime?.trimmingCharacters(in: .whitespacesAndNewlines), !time.isEmpty {
            return sanitizedSearchText(time)
        }
        return AppLanguage.text("最新指数")
    }

    private var rateInfo: (text: String, isPositive: Bool)? {
        if let rate = item.indexDayRate?.trimmingCharacters(in: .whitespacesAndNewlines), !rate.isEmpty {
            let clean = sanitizedSearchText(rate)
                .replacingOccurrences(of: "▲", with: "")
                .replacingOccurrences(of: "▼", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isNeg = (item.indexRateSign ?? 0) < 0 || clean.hasPrefix("-")
            let display = clean.hasPrefix("+") || clean.hasPrefix("-") ? String(clean.dropFirst()) : clean
            return (display, !isNeg)
        }
        if let series = item.indexSeries, series.count >= 2 {
            let last = series[series.count - 1]
            let prev = series[series.count - 2]
            if last > 0 && prev > 0 {
                let diff = last >= prev ? (last - prev) : (prev - last)
                let pct = (Double(diff) / Double(prev)) * 100.0
                return (String(format: "%.2f%%", pct), last >= prev)
            } else if prev == 0 && last > 0 {
                return ("100.00%", true)
            } else if prev == 0 && last == 0 {
                return ("0.00%", true)
            } else {
                return ("100.00%", false)
            }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(displayTitle)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.bottom, 12)

            HStack(spacing: 0) {
                VStack(spacing: 6) {
                    Text(dateLabel)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    Text(formattedIndexValue)
                        .font(.system(size: 22, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 6) {
                    Text(AppLanguage.text("日环比"))
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    if let rate = rateInfo {
                        HStack(spacing: 4) {
                            Text(rate.text)
                                .font(.system(size: 22, weight: .semibold))
                                .monospacedDigit()
                            Text(rate.isPositive ? "▲" : "▼")
                                .font(.system(size: 11, weight: .bold))
                        }
                        .foregroundStyle(rate.isPositive ? wechatRed : wechatGreen)
                    } else {
                        Text("--")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 10)

            Divider()
                .padding(.top, 4)

            if let series = item.indexSeries, series.count >= 2 {
                Text("\(series.count)\(AppLanguage.text("天指数趋势"))")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.top, 16)
                    .padding(.bottom, 10)

                WxIndexTrendChartView(values: series, timestamps: item.indexTimestamps ?? [])
                    .frame(height: 205)
                    .padding(.bottom, 12)
            }

            Divider()

            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 20, height: 20)
                        .shadow(color: Color.black.opacity(0.08), radius: 1, y: 0.5)
                    HStack(spacing: 1.8) {
                        Capsule().fill(wechatGreen).frame(width: 2, height: 6)
                        Capsule().fill(wechatGreen).frame(width: 2, height: 11)
                        Capsule().fill(wechatGreen).frame(width: 2, height: 8)
                        Capsule().fill(wechatGreen).frame(width: 2, height: 5)
                    }
                }
                Text(AppLanguage.text("微信指数"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.top, 12)
        }
    }
}

private struct WxIndexTrendChartView: View {
    let values: [UInt64]
    let timestamps: [UInt64]

    private let wechatGreen = Color(red: 0.03, green: 0.76, blue: 0.38)

    private var yAxisMax: Double {
        let maxVal = values.max() ?? 0
        if maxVal == 0 { return 5 }
        let digits = String(maxVal).count
        if digits > 1 {
            let str = String(maxVal)
            let firstTwo = Int(str.prefix(2)) ?? 10
            let firstOne = Int(str.prefix(1)) ?? 1
            let rounded = (firstTwo % 10 >= 5) ? (firstOne + 1) * 10 : (firstOne * 10 + 5)
            return Double(rounded) * pow(10.0, Double(digits - 2))
        }
        return maxVal > 5 ? 10 : 5
    }

    private func formatYAxis(_ val: Double) -> String {
        if val <= 0 { return "0" }
        if val >= 1_000_000_000 { return "\(Int(val / 1_000_000_000))B" }
        if val >= 1_000_000 { return "\(Int(val / 1_000_000))M" }
        if val >= 1_000 { return "\(Int(val / 1_000))K" }
        return "\(Int(val))"
    }

    private var dateLabels: [String] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
        let fmt: (Date) -> String = { d in
            "\(cal.component(.month, from: d))/\(cal.component(.day, from: d))"
        }
        if timestamps.count == values.count {
            return timestamps.map { fmt(Date(timeIntervalSince1970: TimeInterval($0))) }
        }
        let end = cal.date(byAdding: .day, value: -1, to: Date()) ?? Date()
        return (0..<values.count).map { idx in
            let offset = idx - (values.count - 1)
            let d = cal.date(byAdding: .day, value: offset, to: end) ?? end
            return fmt(d)
        }
    }

    private var xTickIndices: [Int] {
        let n = values.count
        guard n >= 2 else { return Array(0..<n) }
        if n <= 8 { return Array(0..<n) }
        let targetTicks = 7
        var indices: [Int] = []
        let step = Double(n - 1) / Double(targetTicks)
        for i in 0...targetTicks {
            let idx = Int((Double(i) * step).rounded())
            if indices.last != idx {
                indices.append(idx)
            }
        }
        if indices.last != n - 1 {
            indices[indices.count - 1] = n - 1
        }
        return indices
    }

    var body: some View {
        let yMax = max(yAxisMax, 1)
        let ticks = (0...5).map { Double($0) * (yMax / 5.0) }.reversed()
        let labels = dateLabels
        let tickIdxs = xTickIndices

        VStack(spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .trailing) {
                    ForEach(Array(ticks.enumerated()), id: \.offset) { idx, val in
                        Text(formatYAxis(val))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        if idx < 5 {
                            Spacer(minLength: 0)
                        }
                    }
                }
                .frame(width: 34)

                GeometryReader { _ in
                    Canvas { context, size in
                        let w = size.width
                        let h = size.height
                        let padTop: CGFloat = 6
                        let padBot: CGFloat = 6
                        let plotH = max(h - padTop - padBot, 1)

                        for i in 0...5 {
                            let y = padTop + plotH * CGFloat(i) / 5.0
                            var grid = Path()
                            grid.move(to: CGPoint(x: 0, y: y))
                            grid.addLine(to: CGPoint(x: w, y: y))
                            if i == 5 {
                                context.stroke(
                                    grid,
                                    with: .color(Color.secondary.opacity(0.25)),
                                    lineWidth: 0.7
                                )
                            } else {
                                context.stroke(
                                    grid,
                                    with: .color(Color.secondary.opacity(0.22)),
                                    style: StrokeStyle(lineWidth: 0.7, dash: [3, 3])
                                )
                            }
                        }

                        guard values.count >= 2 else { return }
                        let count = values.count - 1
                        let pts: [CGPoint] = values.enumerated().map { idx, v in
                            let x = w * CGFloat(idx) / CGFloat(count)
                            let ratio = min(max(Double(v) / yMax, 0), 1)
                            let y = padTop + plotH * CGFloat(1.0 - ratio)
                            return CGPoint(x: x, y: y)
                        }

                        var linePath = Path()
                        linePath.move(to: pts[0])
                        for i in 0..<(pts.count - 1) {
                            let p0 = i > 0 ? pts[i - 1] : pts[0]
                            let p1 = pts[i]
                            let p2 = pts[i + 1]
                            let p3 = (i + 2 < pts.count) ? pts[i + 2] : pts[pts.count - 1]
                            let tension: CGFloat = 6.0
                            let cp1 = CGPoint(
                                x: p1.x + (p2.x - p0.x) / tension,
                                y: min(max(p1.y + (p2.y - p0.y) / tension, padTop), padTop + plotH)
                            )
                            let cp2 = CGPoint(
                                x: p2.x - (p3.x - p1.x) / tension,
                                y: min(max(p2.y - (p3.y - p1.y) / tension, padTop), padTop + plotH)
                            )
                            linePath.addCurve(to: p2, control1: cp1, control2: cp2)
                        }

                        var areaPath = linePath
                        areaPath.addLine(to: CGPoint(x: pts.last?.x ?? w, y: padTop + plotH))
                        areaPath.addLine(to: CGPoint(x: pts.first?.x ?? 0, y: padTop + plotH))
                        areaPath.closeSubpath()

                        context.fill(
                            areaPath,
                            with: .linearGradient(
                                Gradient(colors: [wechatGreen.opacity(0.55), wechatGreen.opacity(0.02)]),
                                startPoint: CGPoint(x: 0, y: padTop),
                                endPoint: CGPoint(x: 0, y: padTop + plotH)
                            )
                        )
                        context.stroke(
                            linePath,
                            with: .color(wechatGreen),
                            style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                        )
                    }
                }
            }

            HStack(spacing: 8) {
                Spacer().frame(width: 34)
                HStack(spacing: 0) {
                    ForEach(Array(tickIdxs.enumerated()), id: \.offset) { pos, dataIdx in
                        if pos > 0 {
                            Spacer(minLength: 0)
                        }
                        if dataIdx < labels.count {
                            Text(labels[dataIdx])
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }
        }
    }
}

private struct SearchPageSettingsSheet: View {
    @Binding var showRecent: Bool
    @Binding var showHot: Bool
    let onClearHistory: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            Form {
                Section(AppLanguage.text("搜一搜主页模块")) {
                    Toggle(AppLanguage.text("显示最近搜索"), isOn: $showRecent)
                        .tint(Color(red: 0.03, green: 0.76, blue: 0.38))
                    Toggle(AppLanguage.text("显示大家都在搜 / 热点"), isOn: $showHot)
                        .tint(Color(red: 0.03, green: 0.76, blue: 0.38))
                }
                Section {
                    Button(role: .destructive) {
                        confirmClear = true
                    } label: {
                        HStack {
                            Spacer()
                            Text(AppLanguage.text("清空全部搜索历史"))
                            Spacer()
                        }
                    }
                }
            }
            .navigationTitle(AppLanguage.text("搜索页面设置"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLanguage.text("完成")) { dismiss() }
                }
            }
            .confirmationDialog(
                AppLanguage.text("确认清空最近搜索记录？"),
                isPresented: $confirmClear,
                titleVisibility: .visible
            ) {
                Button(AppLanguage.text("清空"), role: .destructive) {
                    onClearHistory()
                    dismiss()
                }
                Button(AppLanguage.text("取消"), role: .cancel) {}
            }
        }
    }
}

@MainActor
private final class SearchSpeechNarrator: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var activeItemId: String?
    @Published var loadingItemId: String?

    private var _synthesizer: AVSpeechSynthesizer?
    private var avPlayer: AVPlayer?
    nonisolated(unsafe) private var endObserver: NSObjectProtocol?
    nonisolated(unsafe) private var speakTask: Task<Void, Never>?

    override init() {
        super.init()
    }

    deinit {
        speakTask?.cancel()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let existing = _synthesizer {
            return existing
        }
        let created = AVSpeechSynthesizer()
        created.delegate = self
        _synthesizer = created
        return created
    }

    func toggleSpeak(item: GlobalSearchResultPayload, workspace: NativeWorkspace?) {
        if activeItemId == item.id || loadingItemId == item.id {
            stop()
            return
        }
        stop()
        loadingItemId = item.id
        let cleanTitle = sanitizedSearchText(item.title)
        let cleanSummary = sanitizedSearchText(item.summary)
        let fallbackText = [cleanTitle, cleanSummary].filter { !$0.isEmpty }.joined(separator: "。")
        guard !fallbackText.isEmpty else {
            loadingItemId = nil
            return
        }

        speakTask = Task { [weak self] in
            guard let self else { return }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)

            var remoteURL: URL?
            var serverText: String?
            if let workspace, workspace.phase == .connected {
                if case .success(let reply) = await workspace.callMobileFeature("ting_action", params: [
                    "op": "baike_tts",
                    "query": cleanTitle.isEmpty ? cleanSummary : cleanTitle,
                    "title": cleanTitle,
                    "web_url": item.url,
                ]) {
                    if let urlStr = reply.ting?.playInfo?.playUrl, let url = URL(string: urlStr) {
                        remoteURL = url
                    }
                    if let t = reply.ting?.playInfo?.ttsText ?? reply.ting?.lyric,
                       !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        serverText = t
                    }
                }
            }
            guard !Task.isCancelled else {
                loadingItemId = nil
                return
            }
            loadingItemId = nil
            activeItemId = item.id

            if let remoteURL {
                let pItem = AVPlayerItem(url: remoteURL)
                let player = AVPlayer(playerItem: pItem)
                self.avPlayer = player
                self.endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: pItem,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.stop()
                    }
                }
                player.play()
                return
            }

            let utterance = AVSpeechUtterance(string: serverText ?? fallbackText)
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            ensureSynthesizer().speak(utterance)
        }
    }

    func stop() {
        speakTask?.cancel()
        speakTask = nil
        loadingItemId = nil
        activeItemId = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        avPlayer?.pause()
        avPlayer = nil
        if let syn = _synthesizer, syn.isSpeaking || syn.isPaused {
            syn.stopSpeaking(at: .immediate)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.activeItemId = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.activeItemId = nil
        }
    }
}
