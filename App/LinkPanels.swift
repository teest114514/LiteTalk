import AVFoundation
import SwiftUI
import UIKit

private let wechatMediaUserAgent =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 MicroMessenger/8.0.50"

@MainActor
private final class MusicArtworkCache {
    static let shared = MusicArtworkCache()
    private let cache = NSCache<NSURL, UIImage>()

    func image(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: UIImage, for url: URL) {
        cache.setObject(image, forKey: url as NSURL)
    }
}

struct MusicArtworkImage: View {
    let url: URL?
    var cornerRadius: CGFloat = 6
    var size: CGFloat = 56
    var fallbackSymbol: String = "music.note"
    var fallbackContent: (() -> AnyView)? = nil

    @State private var loaded: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(Color.black.opacity(0.22))
            if let loaded, loadedURL == url {
                Image(uiImage: loaded)
                    .resizable()
                    .scaledToFill()
            } else if let fallbackContent {
                fallbackContent()
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.78))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url else {
                loaded = nil
                loadedURL = nil
                return
            }
            if let cached = MusicArtworkCache.shared.image(for: url) {
                loaded = cached
                loadedURL = url
                return
            }
            if let img = await Self.fetchImage(url: url) {
                MusicArtworkCache.shared.store(img, for: url)
                if !Task.isCancelled {
                    loaded = img
                    loadedURL = url
                }
            }
        }
    }

    private static func fetchImage(url: URL) async -> UIImage? {
        var candidates = [url]
        if var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if comps.scheme == "http" {
                comps.scheme = "https"
                if let alt = comps.url { candidates.append(alt) }
            } else if comps.scheme == "https" {
                comps.scheme = "http"
                if let alt = comps.url { candidates.append(alt) }
            }
        }
        for candidate in candidates {
            var req = URLRequest(url: candidate)
            req.timeoutInterval = 12
            req.setValue(wechatMediaUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let img = UIImage(data: data) {
                return img
            }
        }
        return nil
    }
}

@MainActor
@Observable
final class MusicCardAudioPlayer {
    static let shared = MusicCardAudioPlayer()

    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var timeControlObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var resolveTask: Task<Void, Never>?
    private var resolvedCache: [String: (url: URL, fetchedAt: Date)] = [:]
    private(set) var currentURL: URL?
    private(set) var currentKey: String?
    private(set) var resolvingKey: String?
    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var lastError: String?

    private init() {}

    func isPlaying(url: URL?) -> Bool {
        guard let url else { return false }
        return isPlaying && currentURL == url
    }

    func isLoading(url: URL?) -> Bool {
        guard let url else { return false }
        return isLoading && currentURL == url
    }

    func error(for url: URL?) -> String? {
        guard let url, currentURL == url else { return nil }
        return lastError
    }

    func isPlaying(key: String) -> Bool {
        isPlaying && currentKey == key
    }

    func isLoading(key: String) -> Bool {
        (isLoading && currentKey == key) || resolvingKey == key
    }

    func error(forKey key: String) -> String? {
        currentKey == key ? lastError : nil
    }

    func toggle(url: URL) {
        toggle(url: url, key: url.absoluteString)
    }

    func toggle(card: LinkCard, key: String) {
        if resolvingKey == key {
            resolveTask?.cancel()
            resolveTask = nil
            resolvingKey = nil
            isLoading = false
            return
        }
        if currentKey == key, let player, currentURL != nil {
            lastError = nil
            if isPlaying || isLoading {
                player.pause()
                isPlaying = false
                isLoading = false
            } else {
                isLoading = true
                player.play()
            }
            return
        }
        if let direct = card.music?.playableURL {
            startPlayback(url: direct, key: key)
            return
        }
        if let cached = resolvedCache[key], Date().timeIntervalSince(cached.fetchedAt) < 600 {
            startPlayback(url: cached.url, key: key)
            return
        }
        stop()
        currentKey = key
        resolvingKey = key
        isLoading = true
        isPlaying = false
        lastError = nil
        resolveTask = Task { @MainActor [weak self] in
            let resolved = await Self.resolveStreamURL(for: card)
            guard let self, !Task.isCancelled, self.resolvingKey == key else { return }
            self.resolvingKey = nil
            self.resolveTask = nil
            if let resolved {
                self.resolvedCache[key] = (resolved, Date())
                self.startPlayback(url: resolved, key: key)
            } else {
                self.isLoading = false
                self.lastError = "暂无可播放音频，点击卡片可打开网页"
            }
        }
    }

    private func toggle(url: URL, key: String) {
        if currentKey == key, let player {
            lastError = nil
            if isPlaying || isLoading {
                player.pause()
                isPlaying = false
                isLoading = false
            } else {
                isLoading = true
                player.play()
            }
            return
        }
        startPlayback(url: url, key: key)
    }

    private func startPlayback(url: URL, key: String) {
        stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "User-Agent": wechatMediaUserAgent,
            ],
        ])
        let item = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: item)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isPlaying = false
                self?.isLoading = false
            }
        }
        timeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            let status = observed.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.player === observed else { return }
                switch status {
                case .playing:
                    self.isPlaying = true
                    self.isLoading = false
                    self.lastError = nil
                case .waitingToPlayAtSpecifiedRate:
                    self.isLoading = true
                case .paused:
                    self.isPlaying = false
                    self.isLoading = false
                @unknown default:
                    break
                }
            }
        }
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            Task { @MainActor [weak self] in
                guard let self, self.player?.currentItem === observedItem else { return }
                if status == .failed {
                    self.isPlaying = false
                    self.isLoading = false
                    if let key = self.currentKey {
                        self.resolvedCache.removeValue(forKey: key)
                    }
                    if let desc = observedItem.error?.localizedDescription, !desc.isEmpty {
                        self.lastError = "音频无法播放"
                    } else {
                        self.lastError = "音频无法播放"
                    }
                }
            }
        }
        player = newPlayer
        currentURL = url
        currentKey = key
        isLoading = true
        isPlaying = false
        lastError = nil
        newPlayer.play()
    }

    func stop() {
        resolveTask?.cancel()
        resolveTask = nil
        resolvingKey = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        player?.pause()
        player = nil
        currentURL = nil
        currentKey = nil
        isPlaying = false
        isLoading = false
        lastError = nil
    }

    static func canResolveStream(for card: LinkCard) -> Bool {
        qqMusicSongPageURL(for: card) != nil
    }

    private static func qqMusicSongPageURL(for card: LinkCard) -> URL? {
        let validMid: (String) -> Bool = { mid in
            (6...32).contains(mid.count) && mid.unicodeScalars.allSatisfy { scalar in
                (48...57).contains(scalar.value)
                    || (65...90).contains(scalar.value)
                    || (97...122).contains(scalar.value)
                    || scalar.value == 95
                    || scalar.value == 45
            }
        }
        if let dest = card.destination,
           let host = dest.host?.lowercased(),
           ["c.y.qq.com", "i.y.qq.com", "y.qq.com", "c6.y.qq.com"].contains(host) {
            if let mid = URLComponents(url: dest, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name.lowercased() == "songmid" })?
                .value,
               validMid(mid) {
                return URL(string: "https://i.y.qq.com/v8/playsong.html?songmid=\(mid)")
            }
            let comps = dest.pathComponents
            if let idx = comps.firstIndex(of: "songDetail"), comps.indices.contains(idx + 1) {
                let mid = comps[idx + 1]
                if validMid(mid) {
                    return URL(string: "https://i.y.qq.com/v8/playsong.html?songmid=\(mid)")
                }
            }
            if var urlComps = URLComponents(url: dest, resolvingAgainstBaseURL: false),
               urlComps.scheme?.lowercased() == "http" {
                urlComps.scheme = "https"
                return urlComps.url ?? dest
            }
            return dest
        }
        if let rawMid = card.music?.mid, rawMid.hasPrefix("getlinkmid_") {
            var b64 = String(rawMid.dropFirst("getlinkmid_".count))
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let rem = b64.count % 4
            if rem != 0 {
                b64 += String(repeating: "=", count: 4 - rem)
            }
            if let decoded = Data(base64Encoded: b64) {
                var runs: [String] = []
                var current = ""
                for byte in decoded {
                    if (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) {
                        current.append(Character(UnicodeScalar(byte)))
                    } else {
                        if (10...24).contains(current.count) {
                            runs.append(current)
                        }
                        current = ""
                    }
                }
                if (10...24).contains(current.count) {
                    runs.append(current)
                }
                if let mid = runs.max(by: { $0.count < $1.count }) {
                    return URL(string: "https://i.y.qq.com/v8/playsong.html?songmid=\(mid)")
                }
            }
        }
        return nil
    }

    private static func resolveStreamURL(for card: LinkCard) async -> URL? {
        guard let pageURL = qqMusicSongPageURL(for: card) else { return nil }
        var req = URLRequest(url: pageURL)
        req.timeoutInterval = 10
        req.setValue(wechatMediaUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,*/*", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 512 * 1024,
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }
        return extractQQMusicPlayURL(from: html)
    }

    private static func extractQQMusicPlayURL(from html: String) -> URL? {
        guard let marker = html.range(of: "window.__ssrFirstPageData__"),
              let eq = html[marker.upperBound...].firstIndex(of: "="),
              let quoteStart = html[eq...].firstIndex(of: "\"") else {
            return nil
        }
        var idx = html.index(after: quoteStart)
        var escaped = false
        var quoteEnd: String.Index?
        while idx < html.endIndex {
            let ch = html[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                quoteEnd = idx
                break
            }
            idx = html.index(after: idx)
        }
        guard let quoteEnd else { return nil }
        let literal = String(html[quoteStart...quoteEnd])
        guard let inner = try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: [.fragmentsAllowed]) as? String,
              let dict = try? JSONSerialization.jsonObject(with: Data(inner.utf8)) as? [String: Any] else {
            return nil
        }
        let song = dict["song"] as? [String: Any]
        let rawURL = (song?["playUrl"] as? String)
            ?? (song?["m4aUrl"] as? String)
            ?? (dict["playUrl"] as? String)
            ?? (dict["m4aUrl"] as? String)
        guard let rawURL, let url = LinkCard.webAddress(rawURL) else {
            return nil
        }
        if var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           comps.scheme?.lowercased() == "http",
           let host = comps.host?.lowercased(),
           [
               "aqqmusic.tc.qq.com",
               "ws.stream.qqmusic.qq.com",
               "dl.stream.qqmusic.qq.com",
               "isure.stream.qqmusic.qq.com",
           ].contains(host) {
            comps.scheme = "https"
            return comps.url ?? url
        }
        return url
    }
}

struct InspectingMusicTarget: Identifiable, Equatable {
    let id = UUID()
    let card: LinkCard
    var momentPostID: String? = nil
}

struct MusicCardView: View {
    let card: LinkCard
    var interactive = true
    var fallbackCover: (() -> AnyView)? = nil
    var onOpenLink: (() -> Void)? = nil
    private let player = MusicCardAudioPlayer.shared
    @State private var missingAudioNotice = false

    private var artistText: String? {
        card.music?.singer ?? card.summary
    }

    private var sourceLabel: String {
        if let name = card.music?.appName, !name.isEmpty { return name }
        if let src = card.source, !src.isEmpty { return src }
        return "音乐"
    }

    private var sourceBadgeColor: Color {
        switch sourceLabel {
        case let s where s.contains("QQ"): Color(red: 0.16, green: 0.78, blue: 0.45)
        case let s where s.contains("网易"): Color(red: 0.88, green: 0.22, blue: 0.24)
        case let s where s.contains("酷狗"): Color(red: 0.14, green: 0.52, blue: 0.96)
        case let s where s.contains("酷我"): Color(red: 0.96, green: 0.62, blue: 0.08)
        case let s where s.contains("听一听"): Color(red: 0.45, green: 0.36, blue: 0.88)
        default: .teal
        }
    }

    private var playableURL: URL? {
        card.music?.playableURL
    }

    private var playbackKey: String {
        playableURL?.absoluteString ?? card.destination?.absoluteString ?? card.music?.mid ?? card.headline
    }

    private var canPlay: Bool {
        playableURL != nil || MusicCardAudioPlayer.canResolveStream(for: card)
    }

    private var playingThisCard: Bool {
        player.isPlaying(key: playbackKey)
    }

    private var loadingThisCard: Bool {
        player.isLoading(key: playbackKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Button {
                    guard interactive else { return }
                    onOpenLink?()
                } label: {
                    HStack(spacing: 10) {
                        MusicArtworkImage(
                            url: card.music?.coverImageURL,
                            cornerRadius: 6,
                            size: 56,
                            fallbackContent: fallbackCover
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: WeChatEmojiDisplay.bundled.render(card.headline))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if let artist = artistText, !artist.isEmpty {
                                Text(verbatim: WeChatEmojiDisplay.bundled.render(artist))
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.84))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!interactive || onOpenLink == nil)

                if interactive, canPlay {
                    Button {
                        missingAudioNotice = false
                        player.toggle(card: card, key: playbackKey)
                    } label: {
                        Group {
                            if loadingThisCard {
                                ProgressView()
                                    .tint(.white)
                                    .scaleEffect(0.85)
                            } else {
                                Image(systemName: playingThisCard ? "pause.fill" : "play.fill")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(playingThisCard ? "暂停播放" : "播放音乐")
                } else {
                    Button {
                        guard interactive else { return }
                        if let onOpenLink {
                            onOpenLink()
                        } else {
                            missingAudioNotice = true
                        }
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(playableURL != nil ? 0.9 : 0.65))
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(!interactive)
                }
            }
            .padding(10)
            .frame(minWidth: 232, maxWidth: 268, alignment: .leading)
            .background(
                LinearGradient(
                    colors: [
                        Color(red: 0.62, green: 0.51, blue: 0.35),
                        Color(red: 0.51, green: 0.41, blue: 0.27),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 10)
            )

            HStack(spacing: 5) {
                Circle()
                    .fill(sourceBadgeColor)
                    .frame(width: 14, height: 14)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                    }
                Text(sourceLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let durationMS = card.music?.durationMS, durationMS > 0 {
                    let secs = durationMS / 1000
                    Text("· \(secs / 60):\(String(format: "%02u", secs % 60))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let err = player.error(forKey: playbackKey) {
                    Text("· \(err)")
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else if missingAudioNotice && !canPlay {
                    Text("· 此卡片未包含音频直链")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 2)
        }
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct MusicCardRawInspectorPanel: View {
    let card: LinkCard
    var rawXMLLoader: (() async -> String?)? = nil
    var onCloneToCompose: ((LinkCard) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var copiedFeedback: String?
    @State private var loadedRawXML: String?

    private var payload: MusicCardPayload {
        card.music ?? MusicCardPayload(subtype: 3)
    }

    private var rawText: String {
        if let loadedRawXML, !loadedRawXML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return loadedRawXML
        }
        return payload.formattedRawContent(card: card)
    }

    private var rows: [(label: String, value: String)] {
        payload.parameterRows(card: card)
    }

    private func copy(_ text: String, label: String) {
        ChatClipboard.copy(text)
        copiedFeedback = "已复制「\(label)」"
    }

    var body: some View {
        NavigationStack {
            List {
                if let copiedFeedback {
                    Section {
                        Label(copiedFeedback, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.teal)
                            .font(.footnote.weight(.medium))
                    }
                }

                Section("快捷复制") {
                    Button {
                        copy(rawText, label: "原始 XML")
                    } label: {
                        Label("复制原始 XML", systemImage: "doc.on.doc")
                    }
                    Button {
                        let summary = rows.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
                        copy(summary, label: "全部参数")
                    } label: {
                        Label("复制全部参数", systemImage: "list.bullet.clipboard")
                    }
                    if let dataURL = payload.dataURL ?? payload.lowDataURL {
                        Button {
                            copy(dataURL, label: "音频直链")
                        } label: {
                            Label("复制音频直链", systemImage: "waveform")
                        }
                    }
                    if let coverURL = payload.coverURL {
                        Button {
                            copy(coverURL, label: "封面链接")
                        } label: {
                            Label("复制封面链接", systemImage: "photo")
                        }
                    }
                    if let webURL = card.url {
                        Button {
                            copy(webURL, label: "网页链接")
                        } label: {
                            Label("复制网页链接", systemImage: "link")
                        }
                    }
                    if let onCloneToCompose {
                        Button {
                            onCloneToCompose(card)
                        } label: {
                            Label("以此参数新建发送", systemImage: "paperplane")
                        }
                    }
                }

                Section("解析参数（轻点单行即可复制）") {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        Button {
                            copy(row.value, label: row.label)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.label)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(verbatim: row.value)
                                    .font(.footnote.monospaced())
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("原始内容 (XML)") {
                    Text(verbatim: rawText)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(.vertical, 4)
                }
            }
            .navigationTitle("音乐卡片原始内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                if let rawXMLLoader, loadedRawXML == nil {
                    loadedRawXML = await rawXMLLoader()
                }
            }
        }
    }
}

struct LinkCardView: View {
    let card: LinkCard
    var showAction = false
    var cover: UIImage? = nil

    var body: some View {
        if card.kind == .music {
            MusicCardView(card: card, interactive: showAction)
        } else {
            standardCardBody
        }
    }

    private var standardCardBody: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(card.kind.title, systemImage: card.kind.symbol)
                .font(.caption.weight(.semibold)).foregroundStyle(.teal)
            if card.kind == .channels {
                ZStack {
                    RoundedRectangle(cornerRadius: 11).fill(.teal.opacity(0.10))
                    if let cover {
                        GeometryReader { proxy in
                            Image(uiImage: cover).resizable().scaledToFill()
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .clipped()
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                    } else {
                        Image(systemName: "play.rectangle").font(.title2).foregroundStyle(.teal)
                    }
                }
                .frame(height: 118)
                .accessibilityHidden(true)
            }
            Text(verbatim: WeChatEmojiDisplay.bundled.render(card.headline))
                .font(.subheadline.weight(.semibold)).lineLimit(3)
            if let summary = card.summary {
                Text(verbatim: WeChatEmojiDisplay.bundled.render(summary))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            if let source = card.source, source != card.headline {
                Text(source).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if let duration = card.durationSeconds {
                Text("\(duration / 60):\(String(format: "%02u", duration % 60))")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let destination = card.destinationLabel {
                HStack {
                    Text(destination).lineLimit(1).truncationMode(.middle)
                    if showAction {
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.right").accessibilityHidden(true)
                    }
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            if card.kind == .channels, showAction {
                Label("查看视频", systemImage: "play.circle.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(.teal)
            }
        }
        .frame(minWidth: 120, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct MusicAppPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let appID: String

    static let all: [MusicAppPreset] = [
        .init(id: "qq", name: "QQ音乐", appID: "wx5aa333606550dfd5"),
        .init(id: "netease", name: "网易云音乐", appID: "wx8dd6ecd81906fd84"),
        .init(id: "kugou", name: "酷狗音乐", appID: "wx79f2c4418704b4f8"),
        .init(id: "kuwo", name: "酷我音乐", appID: "wxc305711a2a7ad71c"),
        .init(id: "qishui", name: "汽水音乐", appID: "wx4e94b897101f4421"),
        .init(id: "custom", name: "自定义", appID: ""),
    ]
}

@MainActor
struct MusicCardComposePanel: View {
    let recipient: String
    let simulated: Bool
    var initialCard: LinkCard? = nil
    let send: (LinkCard) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var subtype: UInt32
    @State private var selectedPresetID: String
    @State private var title: String
    @State private var singer: String
    @State private var url: String
    @State private var dataURL: String
    @State private var coverURL: String
    @State private var appName: String
    @State private var appID: String

    @State private var album: String
    @State private var mid: String
    @State private var durationSecondsText: String
    @State private var lowURL: String
    @State private var lowDataURL: String
    @State private var genre: String
    @State private var issueDate: String
    @State private var identification: String
    @State private var extInfo: String
    @State private var lyric: String
    @State private var mvObjectID: String
    @State private var mvNonceID: String
    @State private var mvMakerNickname: String
    @State private var mvOperationURL: String

    init(
        recipient: String,
        simulated: Bool,
        initialCard: LinkCard? = nil,
        send: @escaping (LinkCard) -> Void
    ) {
        self.recipient = recipient
        self.simulated = simulated
        self.initialCard = initialCard
        self.send = send
        let m = initialCard?.music
        let initAppName = m?.appName ?? initialCard?.source ?? "QQ音乐"
        let initAppID = m?.appID ?? (initAppName == "QQ音乐" ? "wx5aa333606550dfd5" : "")
        let matchedPreset = MusicAppPreset.all.first { $0.name == initAppName }?.id ?? "custom"
        _subtype = State(initialValue: m?.subtype ?? 3)
        _selectedPresetID = State(initialValue: initialCard == nil ? "qq" : matchedPreset)
        _title = State(initialValue: initialCard?.title ?? "")
        _singer = State(initialValue: m?.singer ?? initialCard?.summary ?? "")
        _url = State(initialValue: initialCard?.url ?? "")
        _dataURL = State(initialValue: m?.dataURL ?? "")
        _coverURL = State(initialValue: m?.coverURL ?? "")
        _appName = State(initialValue: initAppName)
        _appID = State(initialValue: initAppID)
        _album = State(initialValue: m?.album ?? "")
        _mid = State(initialValue: m?.mid ?? "")
        _durationSecondsText = State(initialValue: m?.durationMS.map { "\($0 / 1000)" } ?? "")
        _lowURL = State(initialValue: m?.lowURL ?? "")
        _lowDataURL = State(initialValue: m?.lowDataURL ?? "")
        _genre = State(initialValue: m?.genre ?? "")
        _issueDate = State(initialValue: m?.issueDate ?? "")
        _identification = State(initialValue: m?.identification ?? "")
        _extInfo = State(initialValue: m?.extInfo ?? "")
        _lyric = State(initialValue: m?.lyric ?? "")
        _mvObjectID = State(initialValue: m?.mvObjectID ?? "")
        _mvNonceID = State(initialValue: m?.mvNonceID ?? "")
        _mvMakerNickname = State(initialValue: m?.mvMakerNickname ?? "")
        _mvOperationURL = State(initialValue: m?.mvOperationURL ?? "")
    }

    private var parsedDurationMS: UInt32? {
        let trimmed = durationSecondsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let secs = UInt32(trimmed), secs > 0, secs <= 86_400 else { return nil }
        return secs * 1000
    }

    private var preview: LinkCard? {
        LinkCard.musicDraft(
            subtype: subtype,
            title: title,
            address: url,
            singer: singer,
            album: album,
            coverURL: coverURL,
            dataURL: dataURL,
            lowDataURL: lowDataURL,
            lowURL: lowURL,
            appID: appID,
            appName: appName,
            mid: mid,
            durationMS: parsedDurationMS,
            genre: genre,
            issueDate: issueDate,
            identification: identification,
            extInfo: extInfo,
            lyric: lyric,
            mvObjectID: mvObjectID,
            mvNonceID: mvNonceID,
            mvMakerNickname: mvMakerNickname,
            mvOperationURL: mvOperationURL
        )
    }

    private var placeholderPreview: LinkCard {
        LinkCard(
            kind: .music,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "歌曲名称" : title,
            summary: singer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "歌手名" : singer,
            url: "https://example.invalid/song",
            source: appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "QQ音乐" : appName,
            durationSeconds: nil,
            music: MusicCardPayload(
                subtype: subtype,
                singer: singer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "歌手名" : singer,
                coverURL: LinkCard.webAddress(coverURL.trimmingCharacters(in: .whitespacesAndNewlines))?.absoluteString,
                appID: appID,
                appName: appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "QQ音乐" : appName,
                durationMS: parsedDurationMS
            )
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("实时预览") {
                    Label(recipient, systemImage: "bubble.left")
                    HStack {
                        Spacer(minLength: 0)
                        MusicCardView(card: preview ?? placeholderPreview, interactive: false)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 4)
                }

                Section("卡片类型与来源") {
                    Picker("协议类型", selection: $subtype) {
                        Text("经典音乐 (type=3)").tag(UInt32(3))
                        Text("音乐 MV (type=76)").tag(UInt32(76))
                    }
                    .pickerStyle(.segmented)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(MusicAppPreset.all) { preset in
                                Button {
                                    selectedPresetID = preset.id
                                    if preset.id != "custom" {
                                        appName = preset.name
                                        appID = preset.appID
                                    }
                                } label: {
                                    Text(preset.name)
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            selectedPresetID == preset.id
                                                ? Color.teal.opacity(0.18)
                                                : Color.secondary.opacity(0.12),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(selectedPresetID == preset.id ? Color.teal : Color.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    TextField("来源名称 (appname)", text: $appName)
                    TextField("来源 AppID (appid)", text: $appID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    TextField("歌曲名 (title，必填)", text: $title)
                    TextField("歌手 / 描述 (des / mvSingerName)", text: $singer)
                    TextField("歌曲网页链接 (url，必填 https://)", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("音频直链 (dataurl，可选，支持卡片内播放)", text: $dataURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("专辑封面图链接 (songalbumurl / mvCoverUrl)", text: $coverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("基础参数")
                } footer: {
                    Text("仅支持 HTTP/HTTPS 地址。填入「歌曲名」与「歌曲网页链接」后即可发送。")
                }

                Section {
                    DisclosureGroup("高级自定义参数") {
                        TextField("专辑名 (mvAlbumName)", text: $album)
                        TextField("歌曲 MID (mid)", text: $mid)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("时长（秒 -> musicDuration）", text: $durationSecondsText)
                            .keyboardType(.numberPad)
                        TextField("低带宽网页链接 (lowurl)", text: $lowURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("低码率音频链接 (lowdataurl)", text: $lowDataURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("音乐流派 (mvMusicGenre)", text: $genre)
                        TextField("发行日期 (mvIssueDate)", text: $issueDate)
                        TextField("歌曲标识 (mvIdentification)", text: $identification)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("扩展信息 (mvExtInfo)", text: $extInfo)
                        TextField("歌词 (songlyric)", text: $lyric, axis: .vertical)
                            .lineLimit(1...4)
                        if subtype == 76 {
                            TextField("MV ObjectId (mvObjectId)", text: $mvObjectID)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("MV NonceId (mvNonceId)", text: $mvNonceID)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("MV 作者昵称 (mvMakerFinderNickname)", text: $mvMakerNickname)
                            TextField("MV 运营链接 (mvOperationUrl)", text: $mvOperationURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                }

                Section {
                    Button(simulated ? AppLanguage.text("在本机演示发送") : AppLanguage.text("发送音乐卡片")) {
                        guard let preview else { return }
                        send(preview)
                    }
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(preview == nil)
                }
            }
            .navigationTitle("发送音乐卡片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("示例") {
                        selectedPresetID = "qq"
                        appName = "QQ音乐"
                        appID = "wx5aa333606550dfd5"
                        title = "明天过后"
                        singer = "张杰"
                        album = "明天过后"
                        url = "https://y.qq.com/n/ryqq/songDetail/0039MnYb0qxYhV"
                        dataURL = "https://example.invalid/audio/demo.mp3"
                        coverURL = "https://y.qq.com/music/photo_new/T002R300x300M000003y8dsH2wBHlo.jpg"
                        durationSecondsText = "242"
                    }
                }
            }
        }
    }
}

@MainActor
struct ChannelsLinkCardView: View {
    let card: LinkCard
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var showAction = false
    var usesLiveLookup = true
    var permits: () -> Bool = { true }
    @State private var cover: (request: ChannelsCoverRequest, image: UIImage)?

    var body: some View {
        let request = permits() ? workspace?.channelsCoverRequest(key, in: store, cachedOnly: !usesLiveLookup) : nil
        LinkCardView(card: card, showAction: showAction, cover: cover?.request == request ? cover?.image : nil)
            .task(id: request) {
                guard !Task.isCancelled else { return }
                cover = nil
                guard let request, let workspace else { return }
                for attempt in 0..<ChannelsCoverRetryPolicy.visibleAttempts {
                    let result = await workspace.loadChannelsCover(request, store: store, permits: permits)
                    guard !Task.isCancelled, permits(), workspace.channelsCoverRequest(key, in: store) == request else { return }
                    switch result {
                    case .ready(let image): cover = (request, image); return
                    case .retry(let at) where attempt + 1 < ChannelsCoverRetryPolicy.visibleAttempts:
                        do { try await ContinuousClock().sleep(until: at) } catch { return }
                    case .retry, .unavailable: return
                    }
                }
            }
    }
}

@MainActor
struct LinkComposePanel: View {
    let recipient: String
    let simulated: Bool
    let send: (LinkCard) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var title = ""
    @State private var summary = ""
    @State private var thumbnail = ""
    private var preview: LinkCard? {
        LinkCard.draft(title: title, address: address, summary: summary, thumb: thumbnail)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("网页地址")
                    TextField("标题", text: $title)
                    TextField("简介（可选）", text: $summary, axis: .vertical).lineLimit(1...4)
                } header: {
                    Text("卡片内容")
                } footer: {
                    Text("填入网页地址和标题。小而美不会访问网页，也不会自动读取剪贴板。")
                }
                Section {
                    DisclosureGroup("可选缩略图") {
                        TextField("图片的网页地址", text: $thumbnail)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Text("小而美不加载缩略图；收件人的客户端可能访问这个地址。缩略图不支持内网 IP、自定义端口或地址片段。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Label(recipient, systemImage: "bubble.left")
                    if let preview {
                        LinkCardView(card: preview)
                        if let thumb = preview.thumbnailURL {
                            LabeledContent("缩略图地址") {
                                Text(LinkCard.webAddress(thumb)?.host(percentEncoded: true) ?? "")
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                    Button(simulated ? AppLanguage.text("在本机演示发送") : AppLanguage.text("发送")) {
                        guard let preview else { return }
                        send(preview)
                    }
                    .font(.body.weight(.semibold)).frame(minHeight: 44)
                    .disabled(preview == nil)
                } header: {
                    Text("发送预览")
                } footer: {
                    Text("仅支持 HTTP 或 HTTPS 地址，不接受带账号密码的链接。")
                }
            }
            .navigationTitle("分享链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}

@MainActor
struct LinkOpenPanel: View {
    let link: ChatWebLink
    let open: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let card = link.card { LinkCardView(card: card) }
                    if link.isQuoted {
                        Label("地址来自这条回复内嵌的卡片。", systemImage: "quote.bubble")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("实际地址").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: link.host).font(.headline)
                        Text(verbatim: link.address.absoluteString).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                    if link.address.scheme == "http" {
                        Label("此地址使用未加密的 HTTP。", systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Text("继续后将离开小而美。请先核对实际地址。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(action: open) {
                        Label("继续打开", systemImage: "arrow.up.right.square")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("打开外部链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}
