import Foundation

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let storageKey = "xiaomei.appearance.v1"
    var id: Self { self }

    init(saved: String) { self = Self(rawValue: saved) ?? .system }

    var title: String {
        switch self {
        case .system: String(localized: "跟随系统")
        case .light: String(localized: "浅色")
        case .dark: String(localized: "深色")
        }
    }
}

#if os(iOS)
import SwiftUI

extension AppAppearance {
    var preferredScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }
}

enum AppPalette {
    static let accent = Color("XiaoeAccent")
    static let chatCanvas = Color("ChatCanvas")
    static let incomingBubble = Color("ChatIncoming")
    static let outgoingBubble = Color("ChatOutgoing")

    static func bubble(outgoing: Bool) -> Color {
        outgoing ? outgoingBubble : incomingBubble
    }
}

@MainActor
struct AppAppearancePanel: View {
    @Binding var selection: AppAppearance

    var body: some View {
        Form {
            Section("聊天预览") { preview }
            Section {
                ForEach(AppAppearance.allCases) { option in
                    Button {
                        selection = option
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: option.symbol)
                                .foregroundStyle(AppPalette.accent)
                                .frame(width: 26)
                                .accessibilityHidden(true)
                            Text(option.title).foregroundStyle(.primary)
                            Spacer(minLength: 7)
                            if selection == option {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(AppPalette.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == option ? .isSelected : [])
                }
            } header: {
                Text("界面外观")
            } footer: {
                Text("仅影响这台设备上的小而美。跟随系统会随 iOS 外观设置切换。")
            }
        }
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("小而美", systemImage: "bubble.left.and.bubble.right")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppPalette.accent)
            sample("就这么定了，周末见。", outgoing: false)
            sample("好，到时候见。", outgoing: true)
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.chatCanvas, in: RoundedRectangle(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.primary.opacity(0.10)) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("聊天配色预览")
    }

    private func sample(_ text: LocalizedStringKey, outgoing: Bool) -> some View {
        Text(text)
            .font(.subheadline)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(AppPalette.bubble(outgoing: outgoing), in: RoundedRectangle(cornerRadius: 11))
            .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
    }
}
#endif
