import SwiftUI
import UIKit

enum MessageBatchExporter {
    struct ManifestItem: Codable, Equatable {
        let id: String
        let sender: String
        let timestamp: TimeInterval
        let body: String
        let mediaFile: String?
    }

    struct Manifest: Codable, Equatable {
        let chatTitle: String
        let exportedAt: TimeInterval
        let messageCount: Int
        let items: [ManifestItem]
    }

    @MainActor
    static func exportArchive(
        chatTitle: String,
        messages: [ChatMessage],
        store: DemoStore,
        mediaURLForMessage: (ChatMessage) -> (filename: String, url: URL)?
    ) throws -> URL {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory
            .appendingPathComponent("xiaomei-batch-export-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let mediaDir = stagingDir.appendingPathComponent("media", isDirectory: true)
        var transcriptLines: [String] = ["# \(chatTitle)", ""]
        var manifestItems: [ManifestItem] = []
        let formatter = ISO8601DateFormatter()

        for (index, msg) in messages.enumerated() {
            let sender = msg.outgoing
                ? AppLanguage.text("我")
                : (store.verifiedSender(msg)?.displayName ?? msg.groupSenderID ?? chatTitle)
            let dateStr = formatter.string(from: msg.date)
            let summary = store.displayBody(msg)
            var relativeMediaPath: String? = nil

            if let resolved = mediaURLForMessage(msg), fm.fileExists(atPath: resolved.url.path) {
                if !fm.fileExists(atPath: mediaDir.path) {
                    try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)
                }
                let safeName = resolved.filename
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: ":", with: "_")
                let destName = String(format: "%04d_%@", index + 1, safeName)
                let destURL = mediaDir.appendingPathComponent(destName)
                try fm.copyItem(at: resolved.url, to: destURL)
                relativeMediaPath = "media/\(destName)"
            }

            if let relativeMediaPath {
                transcriptLines.append("[\(dateStr)] \(sender): \(summary) (\(relativeMediaPath))")
            } else {
                transcriptLines.append("[\(dateStr)] \(sender): \(summary)")
            }
            manifestItems.append(ManifestItem(
                id: msg.id,
                sender: sender,
                timestamp: msg.timestamp,
                body: summary,
                mediaFile: relativeMediaPath
            ))
        }

        let txtURL = stagingDir.appendingPathComponent("messages.txt")
        try transcriptLines.joined(separator: "\n").write(to: txtURL, atomically: true, encoding: .utf8)

        let manifest = Manifest(
            chatTitle: chatTitle,
            exportedAt: Date().timeIntervalSince1970,
            messageCount: manifestItems.count,
            items: manifestItems
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestURL = stagingDir.appendingPathComponent("manifest.json")
        try encoder.encode(manifest).write(to: manifestURL)

        let outputZip = fm.temporaryDirectory
            .appendingPathComponent("XiaoeMei-Export-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).zip")
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: stagingDir, options: [.forUploading], error: &coordError) { zipURL in
            do {
                if fm.fileExists(atPath: outputZip.path) {
                    try fm.removeItem(at: outputZip)
                }
                try fm.copyItem(at: zipURL, to: outputZip)
            } catch {
                copyError = error
            }
        }
        if let coordError { throw coordError }
        if let copyError { throw copyError }
        return outputZip
    }
}

struct BatchExportPanel: View {
    let chatTitle: String
    let messages: [ChatMessage]
    let initialSelected: MessageKey?
    let store: DemoStore
    let workspace: NativeWorkspace?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedKeys: Set<MessageKey> = []
    @State private var exportURL: URL?
    @State private var exportError: String?
    @State private var exporting = false

    private var exportableMessages: [ChatMessage] {
        messages.filter { !store.isRecalled($0.serviceKey) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Button(AppLanguage.text("全选")) {
                            selectedKeys = Set(exportableMessages.map(\.key))
                        }
                        Spacer()
                        Button(AppLanguage.text("清空")) {
                            selectedKeys.removeAll()
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                Section(header: Text(AppLanguage.text("选择要导出的消息（含已缓存媒体）"))) {
                    ForEach(exportableMessages) { msg in
                        let isSelected = selectedKeys.contains(msg.key)
                        Button {
                            if isSelected {
                                selectedKeys.remove(msg.key)
                            } else {
                                selectedKeys.insert(msg.key)
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? .teal : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(msg.outgoing ? AppLanguage.text("我") : chatTitle)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(msg.date, style: .time)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    Text(verbatim: store.displayBody(msg))
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let exportError {
                    Section {
                        Text(verbatim: exportError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(AppLanguage.text("批量导出消息"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(exporting ? AppLanguage.text("打包中…") : AppLanguage.text("导出 (\(selectedKeys.count))")) {
                        runExport()
                    }
                    .disabled(exporting || selectedKeys.isEmpty)
                }
            }
            .sheet(item: Binding(
                get: { exportURL.map(ExportedZipItem.init(url:)) },
                set: { item in
                    if item == nil {
                        if let url = exportURL { try? FileManager.default.removeItem(at: url) }
                        exportURL = nil
                    }
                }
            )) { item in
                ZipDocumentExporter(url: item.url) {
                    if let url = exportURL { try? FileManager.default.removeItem(at: url) }
                    exportURL = nil
                    dismiss()
                }
            }
            .onAppear {
                if selectedKeys.isEmpty {
                    if let initialSelected {
                        selectedKeys.insert(initialSelected)
                    } else {
                        selectedKeys = Set(exportableMessages.suffix(20).map(\.key))
                    }
                }
            }
        }
    }

    private func runExport() {
        let chosen = exportableMessages.filter { selectedKeys.contains($0.key) }
        guard !chosen.isEmpty else { return }
        exporting = true
        exportError = nil
        do {
            let url = try MessageBatchExporter.exportArchive(
                chatTitle: chatTitle,
                messages: chosen,
                store: store
            ) { msg in
                if let file = msg.attachedFile,
                   let staged = workspace?.cachedFile(msg.key, cachedOnly: true) {
                    return (file.name, staged.url)
                }
                if msg.attachedImage != nil,
                   let orig = workspace?.cachedOriginal(msg.key) {
                    return ("image_\(msg.id).jpg", orig.url)
                }
                return nil
            }
            exportURL = url
            exporting = false
        } catch {
            exportError = AppLanguage.text("打包导出失败，请稍后重试。")
            exporting = false
        }
    }
}

private struct ExportedZipItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ZipDocumentExporter: UIViewControllerRepresentable {
    let url: URL
    let onFinish: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: () -> Void
        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onFinish() }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onFinish() }
    }
}
