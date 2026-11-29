import SwiftUI
import UIKit

struct LinkCardView: View {
    let card: LinkCard
    var showAction = false
    var cover: UIImage? = nil

    var body: some View {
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
                    Button(simulated ? String(localized: "在本机演示发送") : String(localized: "发送")) {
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
