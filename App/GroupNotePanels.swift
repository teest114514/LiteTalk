import SwiftUI

struct GroupNoteBubbleView: View {
    let note: GroupNotePayload
    let store: DemoStore
    let canJoin: Bool
    let onJoin: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "list.number")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.teal)
                Text(AppLanguage.text("群接龙"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text("\(note.entries.count) 项")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let title = note.title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            if let format = note.format, !format.isEmpty {
                Text(verbatim: format)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                let visible = Array(note.entries.prefix(5).enumerated())
                ForEach(visible, id: \.offset) { index, entry in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(index + 1).")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(verbatim: entry.text)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }
                }
                if note.entries.count > 5 {
                    Text("…共 \(note.entries.count) 项")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let extra = note.extra, !extra.isEmpty {
                Text(verbatim: extra)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if canJoin {
                Divider().opacity(0.45)
                Button(action: onJoin) {
                    HStack {
                        Text(AppLanguage.text("参与接龙"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.teal)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(width: 248, alignment: .leading)
        .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct GroupNoteEditorSheet: View {
    let chatID: String
    let existingNote: GroupNotePayload?
    let store: DemoStore
    let native: NativeWorkspace
    let onSubmitted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var format: String
    @State private var extra: String
    @State private var newItemText = ""
    @State private var submitting = false
    @State private var errorMessage: String?

    init(
        chatID: String,
        existingNote: GroupNotePayload?,
        store: DemoStore,
        native: NativeWorkspace,
        onSubmitted: @escaping () -> Void
    ) {
        self.chatID = chatID
        self.existingNote = existingNote
        self.store = store
        self.native = native
        self.onSubmitted = onSubmitted
        _title = State(initialValue: existingNote?.title ?? "")
        _format = State(initialValue: existingNote?.format ?? "")
        _extra = State(initialValue: existingNote?.extra ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text(AppLanguage.text("接龙主题"))) {
                    if let existingNote {
                        Text(verbatim: existingNote.title ?? AppLanguage.text("群接龙"))
                            .font(.headline)
                        if let fmt = existingNote.format, !fmt.isEmpty {
                            Text(verbatim: fmt)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        TextField(AppLanguage.text("接龙标题（必填）"), text: $title)
                        TextField(AppLanguage.text("示例格式（可选）"), text: $format)
                        TextField(AppLanguage.text("补充说明（可选）"), text: $extra)
                    }
                }

                if let existingNote, !existingNote.entries.isEmpty {
                    Section(header: Text(AppLanguage.text("已有接龙项"))) {
                        ForEach(Array(existingNote.entries.enumerated()), id: \.offset) { idx, entry in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(idx + 1).")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(verbatim: entry.text)
                                    .font(.subheadline)
                            }
                        }
                    }
                }

                Section(header: Text(existingNote == nil ? AppLanguage.text("第一项内容") : AppLanguage.text("我的接龙内容"))) {
                    TextField(AppLanguage.text("输入接龙内容"), text: $newItemText, axis: .vertical)
                        .lineLimit(2...5)
                }

                if let errorMessage {
                    Section {
                        Text(verbatim: errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existingNote == nil ? AppLanguage.text("发起接龙") : AppLanguage.text("参与接龙"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { dismiss() }
                        .disabled(submitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitting ? AppLanguage.text("发送中…") : AppLanguage.text("发送")) {
                        submit()
                    }
                    .disabled(submitting || !canSubmit)
                }
            }
        }
    }

    private var canSubmit: Bool {
        let trimmedTitle = (existingNote?.title ?? title).trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedItem = newItemText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedTitle.isEmpty && !trimmedItem.isEmpty
    }

    private func submit() {
        let trimmedTitle = (existingNote?.title ?? title).trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedItem = newItemText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedItem.isEmpty else { return }

        submitting = true
        errorMessage = nil
        let account = store.snapshot.account
        let nowSecs = String(Int(Date().timeIntervalSince1970))
        var entries: [(user: String, time: String, text: String)] = (existingNote?.entries ?? []).map {
            ($0.senderId ?? account, $0.createdAt.map(String.init) ?? nowSecs, $0.text)
        }
        entries.append((account, nowSecs, trimmedItem))

        let optFormat = (existingNote?.format ?? format).trimmingCharacters(in: .whitespacesAndNewlines)
        let optExtra = (existingNote?.extra ?? extra).trimmingCharacters(in: .whitespacesAndNewlines)

        Task { @MainActor in
            do {
                let reply = try await native.sendGroupNote(
                    chatID: chatID,
                    title: trimmedTitle,
                    entries: entries,
                    format: optFormat.isEmpty ? nil : optFormat,
                    extra: optExtra.isEmpty ? nil : optExtra,
                    noteID: existingNote?.noteId,
                    author: existingNote?.authorId
                )
                let storedEntries = entries.map {
                    GroupNoteEntry(
                        senderId: $0.user,
                        createdAt: UInt64($0.time),
                        text: $0.text
                    )
                }
                store.appendLocalGroupNote(
                    chatID: chatID,
                    noteID: reply.noteId,
                    title: reply.title,
                    format: optFormat.isEmpty ? nil : optFormat,
                    extra: optExtra.isEmpty ? nil : optExtra,
                    renderedBody: reply.renderedBody,
                    entries: storedEntries,
                    serverMessageID: reply.serverMessageId,
                    createdAt: TimeInterval(reply.serverCreateTime)
                )
                onSubmitted()
                dismiss()
            } catch {
                errorMessage = AppLanguage.text("接龙发送失败，请稍后重试。")
                submitting = false
            }
        }
    }
}
