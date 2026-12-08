import SwiftUI
import UIKit

@MainActor
struct GroupQRCodeSheet: View {
    let chat: Chat
    let title: String
    let store: DemoStore
    let workspace: NativeWorkspace

    @Environment(\.dismiss) private var dismiss
    @State private var payload: GroupQRCodePayload?
    @State private var qrImage: UIImage?
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var showForwardPicker = false
    @State private var forwardQuery = ""
    @State private var forwarding = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Spacer()
                cardContent
                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
                    .padding(.horizontal, 24)
                Spacer()
                if let statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 10)
                }
                if qrImage != nil {
                    actionBar
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(AppLanguage.text("群二维码"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading)
                }
            }
            .task { await load() }
            .sheet(isPresented: $showForwardPicker) {
                forwardPickerSheet
            }
        }
    }

    private var cardContent: some View {
        VStack(spacing: 16) {
            Avatar(chat: chat, size: 54, store: store, workspace: workspace)
                .padding(.top, 28)

            Text(AppLanguage.text("group.qr.title", defaultValue: "群聊：\(title)"))
                .font(.headline)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            Group {
                if loading && qrImage == nil {
                    ProgressView()
                        .frame(width: 220, height: 220)
                } else if let qrImage {
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 220, height: 220)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "qrcode")
                            .font(.system(size: 44))
                            .foregroundStyle(.secondary)
                        Text(errorMessage ?? AppLanguage.text("暂无二维码"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button(AppLanguage.text("重试")) {
                            Task { await load() }
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(width: 220, height: 220)
                }
            }

            Text(payload?.footerWording ?? AppLanguage.text("该二维码7天内有效，重新进入将更新"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.bottom, 26)
        }
        .frame(maxWidth: .infinity)
    }

    private var actionBar: some View {
        HStack(spacing: 0) {
            Button {
                showForwardPicker = true
            } label: {
                Text(AppLanguage.text("转发给朋友"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .disabled(forwarding)

            Divider().frame(height: 18)

            Button {
                copyCardImage()
            } label: {
                Text(AppLanguage.text("复制图片"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }

            Divider().frame(height: 18)

            Button {
                saveCardImage()
            } label: {
                Text(AppLanguage.text("保存图片"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(Color(red: 0.34, green: 0.42, blue: 0.58))
        .padding(.bottom, 20)
        .padding(.horizontal, 16)
    }

    private var forwardPickerSheet: some View {
        NavigationStack {
            let trimmed = forwardQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let chats = store.directoryMatches(trimmed)
            List {
                if chats.isEmpty {
                    ContentUnavailableView(AppLanguage.text("没有可选会话"), systemImage: "person.2")
                } else {
                    ForEach(chats.filter { store.canMessageIdentity($0.id) }) { target in
                        Button {
                            Task { await forwardQR(to: target) }
                        } label: {
                            HStack(spacing: 10) {
                                Avatar(chat: target, size: 36, store: store, workspace: workspace)
                                Text(store.currentTitle(target))
                                    .foregroundStyle(.primary)
                                if target.id.hasSuffix("@openim") {
                                    WeComBadge(corpName: store.snapshot.directory?.contacts[target.id]?.corpName)
                                }
                            }
                        }
                        .disabled(forwarding)
                    }
                }
            }
            .searchable(text: $forwardQuery, prompt: AppLanguage.text("搜索朋友或群聊"))
            .navigationTitle(AppLanguage.text("转发给朋友"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { showForwardPicker = false }
                }
            }
        }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        errorMessage = nil
        statusMessage = nil
        defer { loading = false }
        switch await workspace.loadGroupQRCode(room: chat.id) {
        case .success(let loaded):
            payload = loaded
            if let data = Data(base64Encoded: loaded.imageBase64),
               let image = UIImage(data: data) {
                qrImage = image
            } else {
                errorMessage = AppLanguage.text("二维码图片解码失败")
            }
        case .failure(let err):
            errorMessage = err.message
        }
    }

    private func renderShareCardImage() -> UIImage? {
        let renderer = ImageRenderer(
            content: cardContent
                .frame(width: 340)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        renderer.scale = 3.0
        return renderer.uiImage ?? qrImage
    }

    private func copyCardImage() {
        guard let image = renderShareCardImage() else { return }
        UIPasteboard.general.image = image
        statusMessage = AppLanguage.text("已复制到剪贴板")
    }

    private func saveCardImage() {
        guard let image = renderShareCardImage() else { return }
        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
        statusMessage = AppLanguage.text("已保存到相册")
    }

    private func forwardQR(to target: Chat) async {
        guard !forwarding,
              let image = renderShareCardImage(),
              let jpegData = image.jpegData(compressionQuality: 0.92),
              let picture = OutgoingPicture(jpeg: jpegData) else {
            statusMessage = AppLanguage.text("生成二维码图片失败")
            return
        }
        forwarding = true
        defer { forwarding = false }
        let ok = await store.sendPicture(
            picture,
            to: target.id,
            confirmedRecipient: target.id,
            using: workspace
        )
        showForwardPicker = false
        statusMessage = ok
            ? AppLanguage.text("已转发给 \(store.currentTitle(target))")
            : AppLanguage.text("转发失败，请稍后重试")
    }
}
