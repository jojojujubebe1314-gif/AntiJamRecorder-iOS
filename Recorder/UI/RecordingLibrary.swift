import SwiftUI
import UIKit

@MainActor
final class RecordingLibraryModel: ObservableObject {
    @Published private(set) var sessions: [RecordingSession] = []
    @Published private(set) var isLoading = true
    @Published private(set) var error: String?
    private var loadID = UUID()

    func refresh() async {
        let currentID = UUID()
        loadID = currentID
        isLoading = true
        defer {
            if loadID == currentID { isLoading = false }
        }
        do {
            let loaded = try await Task.detached(priority: .utility) {
                try RecordingSession.loadAll()
            }.value
            guard loadID == currentID, !Task.isCancelled else { return }
            sessions = loaded.filter { !["recording", "paused", "interrupted"].contains($0.state) }
            error = nil
        } catch {
            guard loadID == currentID, !Task.isCancelled else { return }
            self.error = "无法读取本地录音。\(error.localizedDescription)"
        }
    }
}

@MainActor
struct RecordingLibrary: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var model: RecordingLibraryModel
    let playback: RecordingPlayback
    let isVisible: Bool

    var body: some View {
        List {
            if let error = model.error {
                Section {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                    Button("重新载入") { Task { await model.refresh() } }
                }
            }
            if model.sessions.isEmpty {
                Section {
                    if model.isLoading {
                        ProgressView("正在读取录音")
                    } else if model.error == nil {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("还没有录音", systemImage: "tray")
                                .font(.headline)
                            Text("录音结束并保存后，会显示在这里。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                }
            } else {
                Section {
                    ForEach(model.sessions) { session in
                        NavigationLink {
                            RecordingDetail(session: session, recorder: recorder, playback: playback, isVisible: isVisible)
                        } label: {
                            row(session)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("录音记录")
        .refreshable { await model.refresh() }
    }

    private func row(_ session: RecordingSession) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "waveform")
                .font(.body.weight(.medium))
                .frame(width: 33, height: 33)
                .background(RecorderPalette.background, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(session.startedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.headline)
                Text("\(RecordingDisplay.time(session.duration)) · \(session.segments.count) 段 · \(RecordingDisplay.state(session.state))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private struct RecordingDetail: View {
    let session: RecordingSession
    @ObservedObject var recorder: RecorderController
    @ObservedObject var playback: RecordingPlayback
    let isVisible: Bool
    @State private var seekPosition: TimeInterval?
    @State private var verification: VerificationResult?
    @State private var operation: EvidenceOperation?
    @State private var work: Task<Void, Never>?
    @State private var shareItem: ShareItem?
    @State private var feedback: String?
    @State private var previewID = UUID()
    @State private var previewWork: Task<Void, Never>?
    @State private var previewProgress: Double?
    @State private var previewOutput: SpeechPreview.Output?
    @State private var previewFeedback: String?

    var body: some View {
        List {
            recordingSummary
            playbackSection
            if session.segments.count > 1 { segmentsSection }
            eventsSection
            evidenceSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("录音详情")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { playback.attach(session) }
        .onDisappear {
            playback.detach(session.id)
            clearPreview()
            work?.cancel()
        }
        .onChange(of: isVisible) { visible in
            if visible {
                playback.attach(session)
            } else {
                playback.detach(session.id)
                clearPreview()
                work?.cancel()
            }
        }
        .onChange(of: recorder.phase) { phase in
            if phase != .idle {
                playback.suspend()
                playback.useOriginal(sessionID: session.id)
                clearPreview()
            }
        }
        .onChange(of: playback.index) { _ in
            seekPosition = nil
            clearPreview()
        }
        .onChange(of: playback.isAudition) { audition in
            if !audition, previewOutput != nil { clearPreview() }
        }
        .onChange(of: recorder.pendingEvidence.contains(session.id)) { pending in
            if pending {
                verification = nil
                feedback = nil
            }
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(url: item.url) { completed, error in
                shareItem = nil
                Task {
                    feedback = await finishSharing(item, completed: completed, error: error)
                }
            }
            .interactiveDismissDisabled()
        }
    }

    private var recordingSummary: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(session.startedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.title3.weight(.semibold))
                Text("\(RecordingDisplay.time(session.duration)) · \(session.segments.count) 段 · \(RecordingDisplay.state(session.state))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var playbackSection: some View {
        Section("播放") {
            if session.segments.isEmpty {
                Text("没有可播放的音频分段。")
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("第 \(playback.index + 1) / \(session.segments.count) 段")
                        .font(.subheadline.weight(.semibold))
                    Slider(
                        value: Binding(
                            get: { seekPosition ?? playback.position },
                            set: { value in
                                if seekPosition == nil {
                                    playback.seek(to: value)
                                } else {
                                    seekPosition = value
                                }
                            }
                        ),
                        in: 0...max(playback.duration, 0.01),
                        onEditingChanged: updateSeek
                    )
                    .disabled(!canUseAudio || playback.duration <= 0)
                    .accessibilityLabel("分段播放进度")
                    .accessibilityValue(RecordingDisplay.spokenTime(seekPosition ?? playback.position))
                    HStack {
                        Text(RecordingDisplay.time(seekPosition ?? playback.position))
                        Spacer(minLength: 8)
                        Text(RecordingDisplay.time(playback.duration))
                    }
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }

                Button {
                    guard canUseAudio else { return }
                    playback.toggle()
                } label: {
                    Label(playback.isPlaying ? "暂停播放" : "播放", systemImage: playback.isPlaying ? "pause.fill" : "play.fill")
                }
                .disabled(!canUseAudio)

                speechPreviewControls

                Button(action: shareAudio) {
                    Label("分享当前分段音频", systemImage: "square.and.arrow.up")
                }
                .disabled(!canUseAudio || operation != nil)
            }
            if !canUseAudio {
                Text("结束当前录音后，即可在这里播放或分享。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let message = playback.message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var speechPreviewControls: some View {
        if let previewProgress {
            ProgressView("正在准备人声试听", value: previewProgress)
            Button("取消人声试听") { clearPreview() }
        } else if playback.isAudition {
            Button {
                playback.useOriginal(sessionID: session.id)
                clearPreview()
            } label: {
                Label("切回原录音", systemImage: "waveform")
            }
            Text("当前分段使用临时人声滤波。分享和证据包使用原录音。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Button(action: startPreview) {
                Label("人声试听", systemImage: "ear")
            }
            .disabled(!canUseAudio || operation != nil)
            .accessibilityHint("对当前分段生成临时语音频带滤波试听")
        }
        if let previewFeedback {
            Text(previewFeedback)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var segmentsSection: some View {
        Section("音频分段") {
            ForEach(session.segments.indices, id: \.self) { index in
                let segment = session.segments[index]
                Button {
                    if canUseAudio { playback.select(index) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: index == playback.index ? "waveform" : "waveform.path")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("第 \(index + 1) 段")
                            Text(RecordingDisplay.time(RecordingPlayback.length(segment)))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        if index == playback.index {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                    }
                }
                .disabled(!canUseAudio)
                .accessibilityAddTraits(index == playback.index ? .isSelected : [])
            }
        }
    }

    private var eventsSection: some View {
        Section("标记与录音事件") {
            if session.events.isEmpty {
                Text("没有事件记录。")
                    .foregroundStyle(.secondary)
            }
            ForEach(session.events.indices, id: \.self) { index in
                let event = session.events[index]
                if event.kind == "bookmark" {
                    Button {
                        if canUseAudio { playback.seekToEvent(at: event.offset) }
                    } label: {
                        eventRow(event, symbol: "flag.fill")
                    }
                    .disabled(!canUseAudio || session.segments.isEmpty)
                    .accessibilityHint("跳转到标记的录音位置")
                } else {
                    eventRow(event, symbol: "clock")
                }
            }
        }
    }

    private func eventRow(_ event: RecordingEvent, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(eventTitle(event.kind))
                    .font(.subheadline.weight(.semibold))
                Text("\(RecordingDisplay.time(event.offset)) · \(event.time.formatted(date: .omitted, time: .standard))")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                if !event.detail.isEmpty {
                    Text(event.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var evidenceSection: some View {
        Section("本地核对与导出") {
            Button {
                run(.verify)
            } label: {
                Label("核对本地文件", systemImage: "checkmark.shield")
            }
            .disabled(!canUseEvidence || operation != nil)

            Button {
                run(.export)
            } label: {
                Label("导出并分享证据包", systemImage: "archivebox")
            }
            .disabled(!canUseEvidence || operation != nil)

            if let operation {
                ProgressView(operation == .verify ? "正在核对录音文件" : "正在准备证据包")
            } else if recorder.pendingEvidence.contains(session.id) {
                ProgressView("正在检查本地存证")
            }
            if let verification {
                VStack(alignment: .leading, spacing: 8) {
                    Label(verification.summary, systemImage: verification.isValid ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(verification.isValid ? Color(uiColor: .systemGreen) : RecorderPalette.label)
                    ForEach(verification.details.indices, id: \.self) { index in
                        Text(verification.details[index])
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let digest = verification.manifestSHA256 {
                        Text("清单 SHA-256")
                            .font(.footnote.weight(.semibold))
                        Text(digest)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 4)
            }
            if let feedback {
                Text(feedback)
                    .font(.subheadline)
            }
        }
    }

    private var canUseAudio: Bool { recorder.phase == .idle && isVisible }
    private var canUseEvidence: Bool {
        canUseAudio && !recorder.isRecovering && !recorder.pendingEvidence.contains(session.id)
    }

    private func updateSeek(_ editing: Bool) {
        if editing {
            seekPosition = playback.position
        } else if let target = seekPosition {
            playback.seek(to: target)
            seekPosition = nil
        }
    }

    private func shareAudio() {
        guard canUseAudio, session.segments.indices.contains(playback.index) else { return }
        do {
            let url = try session.url(for: session.segments[playback.index])
            feedback = nil
            shareItem = ShareItem(url: url, isTemporaryExport: false)
        } catch {
            feedback = "无法分享当前分段。\(error.localizedDescription)"
        }
    }

    private func startPreview() {
        let selected = playback.index
        guard canUseAudio, previewWork == nil, session.segments.indices.contains(selected) else { return }
        let source: URL
        do {
            source = try session.url(for: session.segments[selected])
        } catch {
            previewFeedback = "无法读取原录音。\(error.localizedDescription)"
            return
        }
        let id = UUID()
        previewID = id
        previewFeedback = nil
        previewProgress = 0
        let render = Task.detached(priority: .utility) {
            try await SpeechPreview.render(source) { fraction in
                await MainActor.run {
                    if previewID == id { previewProgress = fraction }
                }
            }
        }
        previewWork = Task {
            defer {
                if previewID == id {
                    previewWork = nil
                    previewProgress = nil
                }
            }
            do {
                let output = try await withTaskCancellationHandler {
                    try await render.value
                } onCancel: {
                    render.cancel()
                }
                guard !Task.isCancelled, previewID == id, canUseAudio,
                      playback.index == selected else {
                    try? SpeechPreview.discard(output)
                    return
                }
                do {
                    if try playback.audition(output.url, sessionID: session.id, segmentIndex: selected) {
                        previewOutput = output
                    } else {
                        try SpeechPreview.discard(output)
                    }
                } catch {
                    try? SpeechPreview.discard(output)
                    throw error
                }
            } catch {
                if !Task.isCancelled, previewID == id {
                    previewFeedback = "无法使用人声试听。\(error.localizedDescription)"
                }
            }
        }
    }

    private func clearPreview() {
        previewID = UUID()
        previewWork?.cancel()
        previewWork = nil
        previewProgress = nil
        previewFeedback = nil
        guard let output = previewOutput else { return }
        previewOutput = nil
        do {
            try SpeechPreview.discard(output)
        } catch {
            previewFeedback = "临时试听文件未能清理。\(error.localizedDescription)"
        }
    }

    private func run(_ action: EvidenceOperation) {
        guard canUseEvidence, operation == nil else { return }
        operation = action
        feedback = nil
        if action == .verify { verification = nil }
        work = Task {
            defer {
                operation = nil
                work = nil
            }
            do {
                switch action {
                case .verify:
                    let result = try await Task.detached(priority: .utility) { [session] in
                        try EvidenceStore.verify(session)
                    }.value
                    if !Task.isCancelled { verification = result }
                case .export:
                    let url = try await Task.detached(priority: .utility) { [session] in
                        try EvidenceStore.export(session)
                    }.value
                    if Task.isCancelled {
                        _ = await discardExport(url)
                    } else {
                        shareItem = ShareItem(url: url, isTemporaryExport: true)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    let actionLabel = action == .verify ? "本地核对失败" : "无法导出证据包"
                    feedback = "\(actionLabel)。\(error.localizedDescription)"
                }
            }
        }
    }

    private func finishSharing(_ item: ShareItem, completed: Bool, error: String?) async -> String {
        let outcome: String
        if let error {
            outcome = "分享失败。\(error)"
        } else {
            outcome = completed ? "已将文件交给所选分享目标。" : "已取消分享。"
        }
        if item.isTemporaryExport, let cleanup = await discardExport(item.url) {
            return "\(outcome)临时证据包未能清理。\(cleanup)"
        }
        return outcome
    }

    private func discardExport(_ url: URL) async -> String? {
        await Task.detached(priority: .utility) {
            do {
                try EvidenceStore.discardExport(url)
                return nil as String?
            } catch {
                return error.localizedDescription
            }
        }.value
    }

    private func eventTitle(_ kind: String) -> String {
        switch kind {
        case "bookmark": return "用户标记"
        case "start_requested": return "请求开始录音"
        case "capture_started": return "开始采集"
        case "pause_requested": return "请求暂停"
        case "capture_paused": return "采集已暂停"
        case "resume_requested": return "请求继续"
        case "stop_requested": return "请求结束录音"
        case "capture_stopped": return "采集已结束"
        case "saved": return "保存录音"
        case "interruption_began": return "系统中断开始"
        case "interruption_ended": return "系统中断结束"
        case "route_changed": return "音频线路变更"
        case "media_services_lost": return "系统音频服务中断"
        case "media_services_reset": return "系统音频服务已重置"
        case "input_gap": return "检测到输入间断"
        case "storage_low": return "存储空间不足"
        case "write_failed": return "音频写入失败"
        case "recovered": return "录音恢复"
        default: return "录音事件"
        }
    }

    private enum EvidenceOperation {
        case verify, export
    }
}

private struct ShareItem: Identifiable {
    let url: URL
    var isTemporaryExport: Bool
    var id: URL { url }
}

@MainActor
private struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL
    let completion: (Bool, String?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, error in
            let message = error?.localizedDescription
            Task { @MainActor in completion(completed, message) }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
