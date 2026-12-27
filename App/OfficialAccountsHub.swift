import ChatCore
import SwiftUI

// MARK: - 服务号 / 订阅号 / 搜索关注

enum OfficialAccountHubMode: Int, CaseIterable, Identifiable {
    case service = 0, subscription = 1, feed = 2, search = 3
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .service: AppLanguage.text("服务号")
        case .subscription: AppLanguage.text("订阅号")
        case .feed: AppLanguage.text("订阅号更新")
        case .search: AppLanguage.text("搜索关注")
        }
    }
}

private struct OfficialFeedArticleEntry: Identifiable {
    let bizUsername: String
    let accountTitle: String
    let brandIconUrl: String?
    let article: BizArticlePayload
    var id: String { "\(bizUsername)-\(article.id)" }
}

@MainActor
struct OfficialAccountsHubPanel: View {
    let store: DemoStore?
    let workspace: NativeWorkspace?
    var initialMode: OfficialAccountHubMode = .service

    @State private var mode: OfficialAccountHubMode = .service
    @State private var query = ""
    @State private var results: [GlobalSearchResultPayload] = []
    @State private var searching = false
    @State private var loadingMore = false
    @State private var hasMore = false
    @State private var nextOffset: UInt32 = 0
    @State private var submitted = false
    @State private var errorMessage: String?
    @State private var followed: Set<String> = []
    @State private var busy: Set<String> = []
    @State private var openURL: URL?
    @State private var initialized = false
    @State private var feedArticles: [OfficialFeedArticleEntry] = []
    @State private var loadingFeed = false
    @State private var feedError: String?

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var serviceAccounts: [Chat] {
        guard let store else { return [] }
        let service = store.categorizedDirectory(trimmed)[.service] ?? []
        let extra = store.chats.filter {
            $0.id.hasPrefix("gh_") && !store.isContactRemoved($0.id)
                && store.snapshot.directory?.contacts[$0.id]?.businessKind == .service
                && (trimmed.isEmpty || store.matchesIdentity($0, term: trimmed))
        }
        return merge(service, extra)
    }

    private var subscriptionAccounts: [Chat] {
        guard let store else { return [] }
        let official = store.categorizedDirectory(trimmed)[.official] ?? []
        let serviceIDs = Set(serviceAccounts.map(\.id))
        let extra = store.chats.filter {
            $0.id.hasPrefix("gh_") && !store.isContactRemoved($0.id) && !serviceIDs.contains($0.id)
                && (trimmed.isEmpty || store.matchesIdentity($0, term: trimmed))
        }
        return merge(official, extra).filter { !serviceIDs.contains($0.id) }
    }

    private func merge(_ a: [Chat], _ b: [Chat]) -> [Chat] {
        var seen = Set<String>()
        return (a + b).filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker(AppLanguage.text("视图"), selection: $mode) {
                ForEach(OfficialAccountHubMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)

            List {
                switch mode {
                case .service: accountRows(serviceAccounts, emptyTitle: AppLanguage.text("暂无服务号"))
                case .subscription: accountRows(subscriptionAccounts, emptyTitle: AppLanguage.text("暂无订阅号"))
                case .feed: feedRows
                case .search: searchRows
                }
            }
            .listStyle(.plain)
            .refreshable {
                if mode == .feed {
                    await loadSubscriptionFeed(force: true)
                } else {
                    await workspace?.refreshDirectory()
                }
            }
        }
        .searchable(text: $query, prompt: AppLanguage.text("搜索服务号、公众号或微信号"))
        .onSubmit(of: .search) {
            mode = .search
            Task { await search(offset: 0) }
        }
        .navigationTitle(mode == .service ? AppLanguage.text("服务号") : AppLanguage.text("服务号与公众号"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $openURL) { WeChatWebViewerSheet(initialURL: $0, workspace: workspace) }
        .onAppear {
            if !initialized {
                initialized = true
                mode = initialMode
            }
            workspace?.schedulePeerStatusCheck((serviceAccounts + subscriptionAccounts).map(\.id))
            if mode == .feed && feedArticles.isEmpty && !loadingFeed {
                Task { await loadSubscriptionFeed(force: false) }
            }
        }
        .onChange(of: mode) { _, newMode in
            if newMode != .search {
                workspace?.schedulePeerStatusCheck((serviceAccounts + subscriptionAccounts).map(\.id))
            }
            if newMode == .feed && feedArticles.isEmpty && !loadingFeed {
                Task { await loadSubscriptionFeed(force: false) }
            }
        }
        .onChange(of: query) { _, _ in
            if mode == .search { submitted = false }
        }
    }

    private var frequentSubscriptionAccounts: [Chat] {
        let listing = store?.conversationListing("", categories: [])
        return subscriptionAccounts.sorted { lhs, rhs in
            let lt = listing?.latest[lhs.id]?.timestamp ?? 0
            let rt = listing?.latest[rhs.id]?.timestamp ?? 0
            return lt > rt
        }
    }

    @ViewBuilder
    private var feedRows: some View {
        let frequent = Array(frequentSubscriptionAccounts.prefix(12))
        if !frequent.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(AppLanguage.text("常读公众号"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(frequent, id: \.id) { chat in
                                NavigationLink {
                                    OfficialAccountProfileView(
                                        bizUsername: chat.id,
                                        displayTitle: store?.currentTitle(chat) ?? chat.title,
                                        workspace: workspace,
                                        store: store
                                    )
                                } label: {
                                    VStack(spacing: 6) {
                                        if let store {
                                            Avatar(chat: chat, size: 46, store: store, workspace: workspace)
                                        }
                                        Text(store?.currentTitle(chat) ?? chat.title)
                                            .font(.caption2)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .frame(width: 60)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }

        if loadingFeed && feedArticles.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                Text(AppLanguage.text("正在聚合订阅号最新文章…")).foregroundStyle(.secondary)
            }
        } else if feedArticles.isEmpty {
            ContentUnavailableView(
                AppLanguage.text("暂无订阅号更新"),
                systemImage: "newspaper",
                description: Text(feedError ?? AppLanguage.text("关注订阅号并连接账号后，可在此聚合浏览最新文章。"))
            )
            .listRowSeparator(.hidden)
        } else {
            let filtered = trimmed.isEmpty
                ? feedArticles
                : feedArticles.filter {
                    $0.article.title.localizedStandardContains(trimmed)
                        || $0.accountTitle.localizedStandardContains(trimmed)
                        || $0.article.digest.localizedStandardContains(trimmed)
                }
            ForEach(filtered) { entry in
                Button {
                    if let url = URL(string: entry.article.contentUrl),
                       let scheme = url.scheme?.lowercased(),
                       scheme == "http" || scheme == "https" {
                        openURL = url
                    }
                } label: {
                    feedArticleRow(entry)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func feedArticleRow(_ entry: OfficialFeedArticleEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if let icon = entry.brandIconUrl, let iconURL = URL(string: icon) {
                        AsyncImage(url: iconURL) { phase in
                            if case .success(let image) = phase {
                                image.resizable().scaledToFill()
                            } else {
                                Color(.tertiarySystemFill)
                            }
                        }
                        .frame(width: 18, height: 18)
                        .clipShape(Circle())
                    }
                    Text(entry.accountTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if entry.article.createTime > 0 {
                        Text(Date(timeIntervalSince1970: TimeInterval(entry.article.createTime)), format: .dateTime.month().day())
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }

                Text(entry.article.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if !entry.article.digest.isEmpty {
                    Text(entry.article.digest)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if (entry.article.readNum ?? 0) > 0 || (entry.article.likeNum ?? 0) > 0 {
                    HStack(spacing: 12) {
                        if let reads = entry.article.readNum, reads > 0 {
                            Label("\(reads)", systemImage: "eye")
                        }
                        if let likes = entry.article.likeNum, likes > 0 {
                            Label("\(likes)", systemImage: "hand.thumbsup")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
            }

            if let thumbStr = entry.article.coverUrlSquare ?? entry.article.coverUrl,
               let thumbURL = URL(string: thumbStr) {
                AsyncImage(url: thumbURL) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else {
                        Color(.tertiarySystemFill)
                    }
                }
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(.vertical, 4)
    }

    private func loadSubscriptionFeed(force: Bool) async {
        guard let workspace, workspace.phase == .connected else {
            feedError = AppLanguage.text("连接微信账号后可聚合订阅号最新文章。")
            return
        }
        let accounts = Array(frequentSubscriptionAccounts.prefix(15))
        guard !accounts.isEmpty else {
            feedArticles = []
            feedError = AppLanguage.text("暂无已关注的订阅号。")
            return
        }
        if loadingFeed && !force { return }
        loadingFeed = true
        feedError = nil
        defer { loadingFeed = false }

        var aggregated: [OfficialFeedArticleEntry] = []
        var seenURLs = Set<String>()
        let accountInputs: [(id: String, title: String)] = accounts.map {
            ($0.id, store?.currentTitle($0) ?? $0.title)
        }

        // Batch up to 4 concurrent biz_profile_v2 fetches
        var idx = 0
        while idx < accountInputs.count {
            let end = min(idx + 4, accountInputs.count)
            let slice = Array(accountInputs[idx..<end])
            let batchEntries = await withTaskGroup(of: [OfficialFeedArticleEntry].self) { group in
                for item in slice {
                    group.addTask {
                        let res = await workspace.callMobileFeature("biz_profile_v2", params: [
                            "biz_username": item.id,
                            "page_size": 5,
                        ])
                        guard case .success(let reply) = res, let profile = reply.bizProfile else {
                            return []
                        }
                        let resolvedName = (profile.nickname?.isEmpty == false) ? (profile.nickname ?? item.title) : item.title
                        return profile.articles.map { article in
                            OfficialFeedArticleEntry(
                                bizUsername: item.id,
                                accountTitle: resolvedName,
                                brandIconUrl: profile.brandIconUrl,
                                article: article
                            )
                        }
                    }
                }
                var out: [OfficialFeedArticleEntry] = []
                for await list in group { out.append(contentsOf: list) }
                return out
            }
            for entry in batchEntries {
                let dedupKey = entry.article.contentUrl.isEmpty ? entry.id : entry.article.contentUrl
                if seenURLs.insert(dedupKey).inserted {
                    aggregated.append(entry)
                }
            }
            idx = end
        }

        aggregated.sort { $0.article.createTime > $1.article.createTime }
        feedArticles = aggregated
        if aggregated.isEmpty {
            feedError = AppLanguage.text("暂未获取到订阅号近期推送文章。")
        }
    }

    @ViewBuilder
    private func accountRows(_ accounts: [Chat], emptyTitle: String) -> some View {
        if accounts.isEmpty {
            ContentUnavailableView(emptyTitle, systemImage: "newspaper",
                                   description: Text(AppLanguage.text("可在「搜索关注」中查找并关注。")))
                .listRowSeparator(.hidden)
        } else {
            let listing = store?.conversationListing("", categories: [])
            ForEach(accounts, id: \.id) { chat in
                let latest = listing?.latest[chat.id]
                NavigationLink {
                    OfficialAccountProfileView(bizUsername: chat.id,
                                               displayTitle: store?.currentTitle(chat) ?? chat.title,
                                               workspace: workspace, store: store)
                } label: {
                    HStack(spacing: 12) {
                        if let store { Avatar(chat: chat, size: 44, store: store, workspace: workspace) }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(store?.currentTitle(chat) ?? chat.title).font(.body)
                                Spacer()
                                if let latest {
                                    Text(latest.date, format: .dateTime.month().day())
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if let body = latest?.body, !body.isEmpty {
                                Text(body).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    @ViewBuilder
    private var searchRows: some View {
        if searching {
            HStack(spacing: 10) {
                ProgressView()
                Text(AppLanguage.text("正在搜索…")).foregroundStyle(.secondary)
            }
        }
        if results.isEmpty, !searching {
            ContentUnavailableView(
                submitted ? AppLanguage.text("未找到相关账号") : AppLanguage.text("搜索服务号与公众号"),
                systemImage: "magnifyingglass",
                description: Text(errorMessage ?? AppLanguage.text("输入名称或微信号，点击键盘上的搜索。"))
            )
            .listRowSeparator(.hidden)
        }
        ForEach(results) { item in
            searchRow(item)
        }
        if hasMore {
            Button {
                Task { await search(offset: nextOffset) }
            } label: {
                HStack {
                    Spacer()
                    if loadingMore { ProgressView() }
                    else { Text(AppLanguage.text("加载更多")).font(.subheadline.weight(.medium)).foregroundStyle(.green) }
                    Spacer()
                }
            }
            .disabled(loadingMore)
        }
    }

    @ViewBuilder
    private func searchRow(_ item: GlobalSearchResultPayload) -> some View {
        let biz = item.bizUsername ?? ""
        let isFollowed = followed.contains(biz)
            || (store?.snapshot.directory?.contacts[biz] != nil && !biz.isEmpty
                && !(store?.isContactRemoved(biz) ?? false))
        HStack(spacing: 12) {
            if !biz.isEmpty {
                NavigationLink {
                    OfficialAccountProfileView(bizUsername: biz, displayTitle: item.title,
                                               workspace: workspace, store: store)
                } label: {
                    resultLabel(item)
                }
            } else {
                Button {
                    if let url = URL(string: item.url), item.url.hasPrefix("http") { openURL = url }
                } label: { resultLabel(item) }
                .buttonStyle(.plain)
            }
            if !biz.isEmpty {
                if busy.contains(biz) {
                    ProgressView()
                } else if isFollowed {
                    Text(AppLanguage.text("已关注")).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Button(AppLanguage.text("关注")) { Task { await follow(biz) } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(Color(red: 0.03, green: 0.76, blue: 0.38))
                }
            }
        }
    }

    private func resultLabel(_ item: GlobalSearchResultPayload) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: item.iconUrl.flatMap(URL.init(string:))) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else { Image(systemName: "newspaper.fill").foregroundStyle(.secondary) }
            }
            .frame(width: 44, height: 44)
            .background(Color(.tertiarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.title).font(.body).lineLimit(1)
                if !item.summary.isEmpty {
                    Text(verbatim: item.summary).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                if !item.source.isEmpty {
                    Text(verbatim: item.source).font(.caption).foregroundStyle(.teal).lineLimit(1)
                }
            }
        }
    }

    private func search(offset: UInt32) async {
        guard !trimmed.isEmpty else { return }
        guard let workspace, workspace.phase == .connected else {
            errorMessage = AppLanguage.text("连接微信账号后可搜索。")
            return
        }
        submitted = true
        errorMessage = nil
        if offset == 0 { searching = true } else { loadingMore = true }
        defer { searching = false; loadingMore = false }
        switch await workspace.callMobileFeature("biz_search", params: ["query": trimmed, "offset": offset]) {
        case .success(let reply):
            let items = reply.webSearch?.items ?? []
            if offset == 0 { results = items }
            else { for item in items where !results.contains(where: { $0.id == item.id }) { results.append(item) } }
            hasMore = reply.webSearch?.hasMore ?? false
            nextOffset = reply.webSearch?.nextOffset ?? offset + 10
        case .failure(let error):
            if offset == 0 { results = [] }
            errorMessage = error.message
        }
    }

    private func follow(_ biz: String) async {
        guard let workspace, workspace.phase == .connected else { return }
        busy.insert(biz)
        defer { busy.remove(biz) }
        switch await workspace.callMobileFeature("biz_follow", params: ["biz_username": biz, "follow": true]) {
        case .success(let reply):
            if reply.bizFollow?.isSubscribed ?? true { followed.insert(biz) }
            await workspace.refreshDirectory()
        case .failure(let error):
            errorMessage = error.message
        }
    }
}
