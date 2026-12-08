import SwiftUI

struct MessageCardTile: View {
    private enum Card {
        case contact(SharedContactCard)
        case pin(StaticLocationCard)

        var title: String {
            switch self {
            case .contact(let value): value.headline
            case .pin(let value): value.headline
            }
        }
        var caption: String {
            switch self {
            case .contact: "联系人名片"
            case .pin: "静态位置"
            }
        }
        var glyph: String {
            switch self {
            case .contact: "person.crop.rectangle"
            case .pin: "mappin.and.ellipse"
            }
        }
    }

    private let card: Card
    private let permitsLocationAction: () -> Bool
    private let onAddFriend: (() -> Void)?
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(contact: SharedContactCard, onAddFriend: (() -> Void)? = nil) {
        card = .contact(contact)
        permitsLocationAction = { false }
        self.onAddFriend = onAddFriend
    }

    init(location: StaticLocationCard, permits: @escaping () -> Bool) {
        card = .pin(location)
        permitsLocationAction = permits
        self.onAddFriend = nil
    }

    var body: some View {
        switch card {
        case .contact(let contact):
            contactCardBody(contact)
        case .pin(let location):
            locationCardBody(location)
        }
    }

    @ViewBuilder
    private func contactCardBody(_ contact: SharedContactCard) -> some View {
        let cardBg = colorScheme == .dark ? Color(white: 0.17) : Color(uiColor: .secondarySystemGroupedBackground)
        let isChannels = contact.cardKind == "channels"
        Button {
            if !isChannels, let onAddFriend, contact.canAddFriend != false {
                onAddFriend()
            } else if reduceMotion {
                expanded.toggle()
            } else {
                withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
            }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    contactAvatar(contact)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: contact.headline)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isChannels, let cert = contact.certInfo, !cert.isEmpty {
                            Text(verbatim: cert)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if expanded, contact.nickname != nil {
                            Text(verbatim: contact.alias ?? contact.username)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)

                Divider().opacity(0.45)

                HStack {
                    Text(isChannels ? AppLanguage.text("视频号名片") : AppLanguage.text("个人名片"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !isChannels, onAddFriend != nil, contact.canAddFriend != false {
                        Text("添加到通讯录")
                            .font(.caption2)
                            .foregroundStyle(.teal)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .frame(width: 236, alignment: .leading)
            .background(cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func contactAvatar(_ contact: SharedContactCard) -> some View {
        if let raw = contact.avatarUrl, let url = URL(string: raw) {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    contactAvatarPlaceholder(contact)
                }
            }
            .frame(width: 42, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            contactAvatarPlaceholder(contact)
        }
    }

    private func contactAvatarPlaceholder(_ contact: SharedContactCard) -> some View {
        let initial = String(contact.headline.prefix(1))
        return Text(verbatim: initial.isEmpty ? "?" : initial)
            .font(.headline.weight(.semibold))
            .foregroundStyle(.teal)
            .frame(width: 42, height: 42)
            .background(.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func locationCardBody(_ value: StaticLocationCard) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                if reduceMotion { expanded.toggle() }
                else { withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() } }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: card.glyph)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.teal)
                        .frame(width: 36, height: 36)
                        .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: card.caption)
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(verbatim: card.title)
                            .font(.subheadline.weight(.semibold)).lineLimit(expanded ? nil : 2)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.bold()).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(expanded ? Text("收起详情") : Text("展开详情"))

            if expanded {
                Divider().accessibilityHidden(true)
                if let address = value.address, address != value.headline {
                    detail("地址", address)
                }
                detail("纬度", String(value.latitude), numeric: true)
                detail("经度", String(value.longitude), numeric: true)
                Text("坐标系未知，地图图钉可能偏离实际位置。")
                    .font(.caption).foregroundStyle(.secondary)
                LocationCardActions(card: value, permits: permitsLocationAction)
            }
        }
        .frame(maxWidth: 280, alignment: .leading)
    }

    private func detail(_ label: String, _ text: String, numeric: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: text)
                .font(numeric ? .caption.monospacedDigit() : .caption)
                .textSelection(.enabled)
        }
    }
}

private struct LocationCardActions: View {
    let card: StaticLocationCard
    let permits: () -> Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scene
    @State private var action: SharedLocationAction?
    @State private var confirming = false
    @State private var feedback: String?

    private var provider: SharedLocationAction.Provider {
        if #available(iOS 18.4, *) { return .apple }
        return .google
    }

    var body: some View {
        if permits(), let coordinates = SharedLocationAction.coordinates(card) {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    guard scene == .active, permits() else { return }
                    ChatClipboard.copy(coordinates)
                    feedback = "已复制坐标"
                } label: {
                    Label("复制坐标", systemImage: "document.on.document")
                        .frame(minHeight: 44)
                }
                if SharedLocationAction.search.url(card, provider: provider) != nil {
                    mapButton(.search, title: "搜索地点", symbol: "magnifyingglass")
                }
                if SharedLocationAction.pin.url(card, provider: provider) != nil {
                    mapButton(.pin, title: "查看地图图钉", symbol: "map")
                }
                if let feedback {
                    Text(verbatim: feedback).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .confirmationDialog("交给地图显示？", isPresented: $confirming, titleVisibility: .visible,
                                presenting: action) { selected in
                Button("打开\(provider.label)") {
                    action = nil
                    guard scene == .active, permits(), let url = selected.url(card, provider: provider) else { return }
                    openURL(url) { accepted in
                        if !accepted { feedback = "暂时无法打开地图。" }
                    }
                }
                Button("取消", role: .cancel) { action = nil }
            } message: { selected in
                if let value = selected.value(card) {
                    Text("将把「\(value)」交给\(provider.label)。不会启动导航。")
                }
            }
            .onChange(of: scene) { _, phase in
                if phase != .active { confirming = false; action = nil; feedback = nil }
            }
        }
    }

    private func mapButton(_ selected: SharedLocationAction, title: LocalizedStringKey, symbol: String) -> some View {
        Button {
            guard scene == .active, permits() else { return }
            action = selected
            confirming = true
        } label: {
            Label(title, systemImage: symbol).frame(minHeight: 44)
        }
    }
}
