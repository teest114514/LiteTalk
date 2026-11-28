import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct VoiceSelection: Identifiable {
    let key: MessageKey
    var id: MessageKey { key }
}

struct VoiceCard: View {
    let voice: AttachedVoice
    let note: String?

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "waveform")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.teal)
                .frame(width: 44, height: 44)
                .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(String(localized: "语音")).font(.subheadline.weight(.semibold))
                let detail = [voice.lengthLabel, voice.localPart?.label, note].compactMap { $0 }.joined(separator: " · ")
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct VoiceComposePanel: View {
    let recipient: String
    let simulated: Bool
    let submit: (VoiceRecording) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var capture = VoiceCapture()
    @State private var player = VoicePlayer()
    @State private var visible = false
    @State private var note: VoiceRecording?
    @State private var importedName: String?
    @State private var chooseAudio = false
    @State private var importTask: Task<Void, Never>?
    @State private var importToken = UUID()
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label(recipient, systemImage: "bubble.left")
                        .font(.headline)
                    VStack(spacing: 14) {
                        Image(systemName: capture.recording ? "mic.fill" : "waveform")
                            .font(.system(size: 34, weight: .medium))
                            .foregroundStyle(capture.recording ? Color.red : Color.teal)
                            .accessibilityHidden(true)
                        if importTask != nil {
                            ProgressView(String(localized: "正在导入音频…"))
                        } else if capture.recording {
                            Text(VoiceWave.duration(capture.elapsed)).monospacedDigit().font(.title)
                                .accessibilityLabel(String(localized: "media.voice.recorded", defaultValue: "已录制 \(Int(capture.elapsed)) 秒"))
                            ProgressView(value: capture.elapsed, total: VoiceRecording.maxSeconds)
                                .tint(.red)
                                .accessibilityLabel(String(localized: "录音时长"))
                            ProgressView(value: capture.level).tint(.teal).accessibilityHidden(true)
                        } else if let note {
                            if let importedName {
                                Label(importedName, systemImage: "doc")
                                    .font(.subheadline).lineLimit(1).truncationMode(.middle)
                                Text(String(localized: "将作为语音消息发送，不发送源文件。"))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Text(VoiceWave.duration(Double(note.durationMS) / 1000)).monospacedDigit().font(.title)
                            if note.partCount > 1 {
                                Text(String(localized: "media.voice.segmentAdvice", defaultValue: "将分成 \(note.partCount) 段发送，每段不超过 60 秒。"))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if player.duration > 0 {
                                Slider(value: Binding(get: { player.progress }, set: { player.seek($0) }))
                                    .accessibilityLabel(String(localized: "试听进度"))
                            }
                            Button {
                                if player.playing { player.pause() }
                                else {
                                    do {
                                        if player.duration == 0 { try player.start(note.wav) }
                                        else { try player.resume() }
                                    } catch { failure = String(localized: "暂时无法试听这段音频。") }
                                }
                            } label: {
                                Label(player.playing ? String(localized: "暂停试听") : String(localized: "试听"), systemImage: player.playing ? "pause.fill" : "play.fill")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Text(capture.requesting ? String(localized: "等待麦克风授权") : String(localized: "可录音或从「文件」导入，最长 5 分钟"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if let failure { Text(failure).font(.footnote).foregroundStyle(.secondary) }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity)
                    .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                    if simulated {
                        Text(String(localized: "仅在本机演示，不会上传音频。")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
            .navigationTitle(String(localized: "语音消息"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { clear(); dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    if importTask != nil {
                        action(String(localized: "取消导入"), icon: "xmark") { cancelImport() }
                    } else if capture.recording {
                        action(String(localized: "结束录音"), icon: "stop.circle") { finish() }
                    } else if let note {
                        Button(importedName == nil ? String(localized: "重录") : String(localized: "更换")) {
                            let wasImported = importedName != nil
                            player.stop()
                            self.note = nil
                            importedName = nil
                            failure = nil
                            if wasImported { chooseAudio = true }
                        }
                            .buttonStyle(.bordered)
                            .frame(minHeight: 44)
                        action(simulated ? String(localized: "本机演示") : (note.partCount == 1 ? String(localized: "发送语音") : String(localized: "media.voice.sendParts", defaultValue: "发送 \(note.partCount) 段")),
                               icon: "arrow.up.circle.fill") {
                            player.stop()
                            submit(note)
                            self.note = nil
                            importedName = nil
                        }
                    } else {
                        Button {
                            failure = nil
                            chooseAudio = true
                        } label: {
                            Label(String(localized: "导入音频"), systemImage: "folder").frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(capture.requesting)
                        action(String(localized: "开始录音"), icon: "mic.fill") {
                            failure = nil
                            Task {
                                guard visible, scenePhase != .background else { return }
                                do {
                                    try await capture.start()
                                    if !visible || scenePhase == .background { capture.discard() }
                                }
                                catch VoiceIssue.denied { failure = String(localized: "未授予麦克风权限。可在系统设置中开启后再录制。") }
                                catch VoiceIssue.interrupted { return }
                                catch { failure = String(localized: "无法启动麦克风。") }
                            }
                        }
                        .disabled(capture.requesting)
                    }
                }
                .padding()
                .background(.thinMaterial)
            }
        }
        .fileImporter(isPresented: $chooseAudio, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { importAudio(url) }
            else if visible, scenePhase != .background { failure = String(localized: "无法从「文件」读取音频。") }
        }
        .task(id: capture.recording) {
            while capture.recording && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                if !Task.isCancelled && !capture.tick() { finish() }
            }
        }
        .task(id: player.playing) {
            while player.playing && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                if !Task.isCancelled { player.tick() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { clear() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            if notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                let wasRecording = capture.recording
                capture.discard()
                player.stop()
                if wasRecording { failure = String(localized: "录音被系统中断，未发送。") }
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; clear() }
    }

    private func action(_ title: String, icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
    }

    private func finish() {
        do { note = try capture.finish(); importedName = nil }
        catch VoiceIssue.tooShort { failure = String(localized: "录音太短，请重试。") }
        catch { failure = String(localized: "无法读取这段录音。") }
    }

    private func importAudio(_ url: URL) {
        guard visible, scenePhase != .background, importTask == nil,
              !capture.requesting, !capture.recording else { return }
        let token = UUID()
        importToken = token
        player.stop()
        failure = nil
        importTask = Task {
            defer { if importToken == token { importTask = nil } }
            do {
                let audio = try await ImportedVoice.read(url)
                guard !Task.isCancelled, importToken == token, visible, scenePhase != .background else { return }
                importedName = audio.name
                note = audio.recording
            } catch {
                guard !Task.isCancelled, importToken == token, visible, scenePhase != .background else { return }
                switch error {
                case VoiceImportIssue.fileTooLarge: failure = String(localized: "请选择非空且大小不超过 25 MiB 的音频。")
                case VoiceImportIssue.tooLong: failure = String(localized: "音频超过 5 分钟。请先裁剪后再导入。")
                case VoiceIssue.tooShort: failure = String(localized: "这段音频太短，无法作为语音发送。")
                default: failure = String(localized: "无法读取这个音频。可尝试 M4A、MP3、WAV、CAF 或 SILK。")
                }
            }
        }
    }

    private func cancelImport() {
        importToken = UUID()
        importTask?.cancel()
        importTask = nil
    }

    private func clear() {
        cancelImport()
        chooseAudio = false
        capture.discard()
        player.stop()
        note = nil
        importedName = nil
    }
}

@MainActor
struct VoicePlaybackPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var permits: () -> Bool = { true }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var player = VoicePlayer()
    @State private var pending: Task<Void, Never>?
    @State private var token = UUID()
    @State private var wav: Data?
    @State private var loading = false
    @State private var failed = false
    @State private var exportFailureLog: DownloadDiagnostic?
    @State private var failureLog: DownloadDiagnostic?
    @State private var transcription = VoiceTranscription()
    @State private var language = VoiceTranscriptionLanguage.mandarin
    @State private var preparingExport: Task<Void, Never>?
    @State private var exportGeneration = UUID()
    @State private var exportDraft: ExportDraft?
    @State private var exporting: ExportDraft?
    @State private var exportNote: String?

    private struct ExportDraft: Identifiable {
        let source: VoiceExportSource
        let lease: UUID
        let format: VoiceExportFormat
        let copy: VerifiedStagedCopy
        var id: UUID { copy.id }
    }

    private var available: AttachedVoice? {
        guard permits() else { return nil }
        if let workspace,
           workspace.phase != .connected || workspace.inbox !== store || !store.canReadLocalThread(key.threadID) { return nil }
        guard let voice = store.voice(for: key), voice.protectedPacket != nil else { return nil }
        return voice
    }

    var body: some View {
        NavigationStack {
            Group {
                if let voice = available {
                    ScrollView {
                        VStack(spacing: 16) {
                            Image(systemName: "waveform").font(.system(size: 52, weight: .medium))
                                .foregroundStyle(.teal).accessibilityHidden(true)
                            if wav != nil, player.duration > 0 {
                                Slider(value: Binding(get: { player.progress }, set: { player.seek($0) }))
                                    .accessibilityLabel(String(localized: "播放进度"))
                                    .accessibilityValue(VoiceWave.duration(player.elapsed) + " / " + VoiceWave.duration(player.duration))
                                Text(VoiceWave.duration(player.elapsed) + " / " + VoiceWave.duration(player.duration))
                                    .font(.subheadline.monospacedDigit())
                            } else if let time = voice.lengthLabel {
                                Text(time).font(.title2.monospacedDigit())
                            }
                            if loading {
                                ProgressView(String(localized: "正在获取语音…"))
                                Button(String(localized: "取消下载")) { clear() }
                                    .frame(minHeight: 44)
                            } else {
                                Button {
                                    guard scene == .active else { return }
                                    if player.playing { player.pause() }
                                    else if wav != nil {
                                        do { try player.resume(); failed = false } catch { failed = true }
                                    } else { load(voice) }
                                } label: {
                                    Label(player.playing ? String(localized: "暂停播放") : (failed ? String(localized: "重试播放") : String(localized: "播放语音")),
                                          systemImage: player.playing ? "pause.fill" : "play.fill")
                                        .frame(minHeight: 44)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(transcription.phase.busy || preparingExport != nil || exporting != nil)
                            }
                            if failed {
                                Text(String(localized: "暂时无法播放，或此语音格式不受支持。")).font(.footnote).foregroundStyle(.secondary)
                                if let failureLog { DownloadLogButton(diagnostic: failureLog) }
                            }
                            if workspace != nil {
                                transcriptionCard(voice)
                                exportCard
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: 520)
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    ContentUnavailableView(String(localized: "语音已不可播放"), systemImage: "lock")
                }
            }
            .navigationTitle(String(localized: "语音"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(String(localized: "完成")) { clear(); dismiss() } } }
        }
        .task(id: player.playing) {
            while player.playing && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                if !Task.isCancelled { player.tick() }
            }
        }
        .onChange(of: available) { _, _ in clear() }
        .onChange(of: key) { _, _ in clear() }
        .onChange(of: workspace?.connectedInboxLease(store: store)) { _, _ in clearExport() }
        .onChange(of: language) { _, _ in transcription.clear() }
        .onChange(of: scene) { _, phase in
            if phase == .background { clear() }
            else if phase != .active { player.pause() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            if notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                player.pause()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in clear() }
        .sheet(item: $exporting) { draft in
            if let workspace, draft.copy.ready, currentExport(draft.source, lease: draft.lease, workspace: workspace) {
                VerifiedAttachmentExporter(file: draft.copy.staging, exportURL: draft.copy.url) { saved in
                    if saved, exportDraft?.id == draft.id, currentExport(draft.source, lease: draft.lease, workspace: workspace) {
                        exportNote = String(localized: "已保存到「文件」。")
                    }
                    exporting = nil
                }
            } else {
                ContentUnavailableView(String(localized: "语音副本已不可用"), systemImage: "lock")
            }
        }
        .onDisappear { clear() }
    }

    private func transcriptionCard(_ voice: AttachedVoice) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label(String(localized: "本机转文字"), systemImage: "text.bubble").font(.headline)
                Spacer()
                Picker(String(localized: "语音语言"), selection: $language) {
                    ForEach(VoiceTranscriptionLanguage.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .disabled(transcription.phase.busy)
            }
            switch transcription.phase {
            case .idle:
                Text(String(localized: "仅在这台 iPhone 上识别，不会上传语音或保存识别结果。"))
                    .font(.footnote).foregroundStyle(.secondary)
            case .authorizing:
                ProgressView(String(localized: "正在检查语音识别权限…"))
            case .loading:
                ProgressView(String(localized: "正在获取这条语音…"))
            case .recognizing(let part, let total):
                ProgressView(total == 1 ? String(localized: "正在本机识别…") : String(localized: "media.voice.transcribing", defaultValue: "正在本机识别第 \(part)/\(total) 段…"))
            case .result(let text):
                if scene == .active {
                    Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel(String(localized: "识别结果：") + text)
                }
            case .failed(let message):
                Label(message, systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if transcription.phase.busy {
                Button(String(localized: "取消转写"), role: .cancel) { transcription.clear() }
                    .frame(minHeight: 44)
            } else if case .result = transcription.phase {
                Button(String(localized: "清除文字")) { transcription.clear() }
                    .frame(minHeight: 44)
            } else {
                Button {
                    transcribe(voice)
                } label: {
                    Label(String(localized: "转成文字"), systemImage: "waveform.and.magnifyingglass")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(loading || preparingExport != nil || exporting != nil || scene != .active)
            }
        }
        .padding(16)
        .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private var exportCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(String(localized: "导出语音"), systemImage: "square.and.arrow.up").font(.headline)
            if preparingExport != nil {
                ProgressView(String(localized: "正在准备已校验的语音…"))
                Button(String(localized: "取消准备"), role: .cancel) { clearExport() }.frame(minHeight: 44)
            } else if let draft = exportDraft, let workspace,
                      currentExport(draft.source, lease: draft.lease, workspace: workspace), draft.copy.ready {
                LabeledContent(draft.format.title,
                               value: ByteCountFormatter.string(fromByteCount: Int64(draft.copy.bytes), countStyle: .file))
                Button {
                    guard scene == .active, exporting == nil, exportDraft?.id == draft.id,
                          currentExport(draft.source, lease: draft.lease, workspace: workspace), draft.copy.ready else { return }
                    exportNote = nil
                    exporting = draft
                } label: {
                    Label(String(localized: "保存语音到「文件」"), systemImage: "folder").frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                Button(String(localized: "移除临时副本")) { clearExport() }.frame(minHeight: 44)
            } else {
                Text(String(localized: "WAV 适合播放；SILK 保留微信原件，系统可能无法直接播放。"))
                    .font(.footnote).foregroundStyle(.secondary)
                Menu {
                    ForEach(VoiceExportFormat.allCases) { format in
                        Button(format.title) { prepareExport(format) }
                    }
                } label: {
                    Label(String(localized: "选择导出格式"), systemImage: "doc.badge.arrow.up").frame(minHeight: 44)
                }
                .disabled(scene != .active || loading || transcription.phase.busy || exporting != nil)
            }
            if let exportNote { Text(exportNote).font(.footnote).foregroundStyle(.secondary) }
            if let exportFailureLog { DownloadLogButton(diagnostic: exportFailureLog) }
            Text(String(localized: "只有你选择保存位置才会导出；保存到 iCloud Drive 的文件可能会同步。"))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private func currentExport(_ source: VoiceExportSource, lease: UUID, workspace: NativeWorkspace) -> Bool {
        scene != .background && UIApplication.shared.isProtectedDataAvailable && permits() &&
            key == source.key && workspace.connectedInboxLease(store: store) == lease && source.isCurrent(in: store)
    }

    private func prepareExport(_ format: VoiceExportFormat) {
        guard scene == .active, !loading, !transcription.phase.busy, preparingExport == nil, exporting == nil,
              let workspace, let lease = workspace.shortcutDraftScope(store: store),
              let source = VoiceExportSource(key: key, store: store),
              currentExport(source, lease: lease, workspace: workspace) else { return }
        player.pause()
        exportNote = nil
        exportFailureLog = nil
        exportDraft = nil
        let id = UUID()
        exportGeneration = id
        let allowed = {
            exportGeneration == id && currentExport(source, lease: lease, workspace: workspace)
        }
        preparingExport = Task {
            defer { if exportGeneration == id { preparingExport = nil } }
            var stage = DownloadDiagnostic.Stage.request
            do {
                let data: Data
                if !format.encoded, let wav { data = wav }
                else { data = try await workspace.downloadVoice(source.key, encoded: format.encoded, permits: allowed) }
                guard allowed(), !Task.isCancelled else { return }
                stage = .storage
                let copy = try await format.stageNativeBytes(data)
                guard allowed(), !Task.isCancelled, copy.ready else { return }
                exportDraft = .init(source: source, lease: lease, format: format, copy: copy)
            } catch {
                if !Task.isCancelled, allowed() {
                    exportNote = String(localized: "没有取得所选格式的已校验副本，未保存任何文件。")
                    exportFailureLog = .init(format.encoded ? .originalVoice : .voice, error: error, stage: stage)
                }
            }
        }
    }

    private func clearExport() {
        exportGeneration = UUID()
        preparingExport?.cancel()
        preparingExport = nil
        exportDraft = nil
        exporting = nil
        exportNote = nil
        exportFailureLog = nil
    }

    private func transcribe(_ voice: AttachedVoice) {
        guard let workspace, let scope = workspace.shortcutDraftScope(store: store),
              scene == .active, available == voice, !loading, preparingExport == nil, exporting == nil else { return }
        player.pause()
        let allowed = {
            scene != .background && available == voice && workspace.connectedInboxLease(store: store) == scope
        }
        transcription.start(driver: .system(language), permits: allowed) {
            if let wav { return wav }
            return try await workspace.downloadVoice(key, permits: allowed)
        }
    }

    private func load(_ voice: AttachedVoice) {
        guard !loading, preparingExport == nil, exporting == nil, available == voice, scene == .active else { return }
        let request = UUID()
        token = request
        loading = true
        failed = false
        failureLog = nil
        pending = Task {
            defer { if token == request { loading = false; pending = nil } }
            var stage = DownloadDiagnostic.Stage.request
            do {
                let data: Data
                if let workspace { data = try await workspace.downloadVoice(key, permits: permits) }
                else { data = try store.demoVoice(for: key) }
                guard !Task.isCancelled, token == request, available == voice, scene == .active else { return }
                stage = .decode
                try player.start(data)
                wav = data
            } catch {
                if !Task.isCancelled, token == request, available == voice {
                    failed = true
                    failureLog = .init(.voice, error: error, stage: stage)
                }
            }
        }
    }

    private func clear() {
        token = UUID()
        pending?.cancel()
        pending = nil
        transcription.clear()
        clearExport()
        player.stop()
        wav = nil
        loading = false
        failed = false
        failureLog = nil
    }
}
