import AVFoundation
import SwiftUI
import UIKit

@MainActor
struct RecorderHome: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var playback: RecordingPlayback
    var openLibrary: () -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .largeTitle) private var counterSize = 52.0
    @State private var microphoneDenied = false

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                counter
                controls
                status
                if let saved = recorder.lastFinished, recorder.phase == .idle {
                    recent(saved)
                }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .background(RecorderPalette.background.ignoresSafeArea())
        .navigationTitle("清音录音")
        .onAppear(perform: updatePermission)
        .onChange(of: scenePhase) { phase in
            if phase == .active { updatePermission() }
        }
        .onChange(of: recorder.phase) { _ in updatePermission() }
    }

    private var counter: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: phaseIcon)
                    .foregroundStyle(recorder.phase == .recording ? RecorderPalette.meter : Color.white.opacity(0.74))
                    .accessibilityHidden(true)
                Text(phaseTitle)
                    .font(.subheadline.weight(.semibold))
            }

            Text(RecordingDisplay.time(recorder.elapsed))
                .font(.system(size: counterSize, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.42)
                .accessibilityLabel("录音时长")
                .accessibilityValue(RecordingDisplay.spokenTime(recorder.elapsed))

            LevelMeter(level: recorder.phase == .recording ? recorder.level : 0)
                .accessibilityHidden(true)
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RecorderPalette.counter, in: RoundedRectangle(cornerRadius: 26))
    }

    private var controls: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 16) {
                    primaryButton
                    HStack(spacing: 12) {
                        markButton
                        stopButton
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    markButton.frame(maxWidth: .infinity)
                    primaryButton.frame(maxWidth: .infinity)
                    stopButton.frame(maxWidth: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var markButton: some View {
        Button {
            recorder.mark()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            secondaryControl("添加标记", symbol: "flag")
        }
        .buttonStyle(.plain)
        .disabled(recorder.phase != .recording)
        .opacity(recorder.phase == .recording ? 1 : 0.54)
        .accessibilityHint("记录当前位置，以便回听时跳转")
    }

    private var stopButton: some View {
        Button {
            recorder.stop()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } label: {
            secondaryControl("结束保存", symbol: "stop.fill")
        }
        .buttonStyle(.plain)
        .disabled(!canStop)
        .opacity(canStop ? 1 : 0.54)
        .accessibilityHint("结束本次录音并尝试保存已采集的音频")
    }

    private var primaryButton: some View {
        Button(action: primaryAction) {
            VStack(spacing: 9) {
                ZStack {
                    Circle().fill(RecorderPalette.record)
                    if busy {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: primarySymbol)
                            .font(.system(size: 29, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 82, height: 82)
                Text(primaryTitle)
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func secondaryControl(_ title: String, symbol: String) -> some View {
        VStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .semibold))
                .frame(width: 56, height: 56)
                .background(RecorderPalette.surface, in: Circle())
                .frame(height: 82)
            Text(title)
                .font(.footnote.weight(.semibold))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var status: some View {
        if microphoneDenied {
            VStack(alignment: .leading, spacing: 10) {
                Label("需要麦克风权限", systemImage: "mic.slash")
                    .font(.headline)
                Text("请在系统设置中允许清音录音使用麦克风。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(RecorderPalette.surface, in: RoundedRectangle(cornerRadius: 18))
        } else if let message = recorder.message, !message.isEmpty {
            Text(message)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(RecorderPalette.surface, in: RoundedRectangle(cornerRadius: 18))
        } else if recorder.phase == .interrupted {
            Text("系统中断了录音。你可以在麦克风可用后继续，或结束保存已录内容。")
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(RecorderPalette.surface, in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private func recent(_ session: RecordingSession) -> some View {
        Button(action: openLibrary) {
            HStack(spacing: 12) {
                Image(systemName: "waveform")
                    .font(.body.weight(.medium))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("最近录音")
                        .font(.headline)
                    Text("\(RecordingDisplay.state(session.state)) · \(RecordingDisplay.time(session.duration))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .background(RecorderPalette.surface, in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开录音记录")
    }

    private var canStop: Bool {
        switch recorder.phase {
        case .recording, .paused, .interrupted: return true
        case .idle, .starting, .finishing: return false
        }
    }

    private var busy: Bool {
        recorder.isRecovering || recorder.phase == .starting || recorder.phase == .finishing
    }

    private var phaseTitle: String {
        switch recorder.phase {
        case .idle: return recorder.isRecovering ? "正在检查录音记录" : "待录音"
        case .starting: return "正在启动"
        case .recording: return "正在录音"
        case .paused: return "已暂停"
        case .interrupted: return "录音已中断"
        case .finishing: return "正在保存"
        }
    }

    private var phaseIcon: String {
        switch recorder.phase {
        case .recording: return "circle.fill"
        case .paused: return "pause.fill"
        case .interrupted: return "exclamationmark.triangle"
        default: return "waveform"
        }
    }

    private var primaryTitle: String {
        switch recorder.phase {
        case .idle:
            if recorder.isRecovering { return "检查中" }
            return microphoneDenied ? "麦克风设置" : "开始录音"
        case .starting: return "启动中"
        case .recording: return "暂停录音"
        case .paused, .interrupted: return "继续录音"
        case .finishing: return "保存中"
        }
    }

    private var primarySymbol: String {
        switch recorder.phase {
        case .recording: return "pause.fill"
        case .paused, .interrupted: return "play.fill"
        case .idle: return microphoneDenied ? "mic.slash" : "circle.fill"
        default: return "circle.fill"
        }
    }

    private func primaryAction() {
        switch recorder.phase {
        case .idle:
            if microphoneDenied {
                openSettings()
                return
            }
            playback.suspend()
            Task {
                await recorder.start()
                updatePermission()
            }
        case .recording:
            recorder.pause()
        case .paused, .interrupted:
            recorder.resume()
        case .starting, .finishing:
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func updatePermission() {
        if #available(iOS 17.0, *) {
            microphoneDenied = AVAudioApplication.shared.recordPermission == .denied
        } else {
            microphoneDenied = AVAudioSession.sharedInstance().recordPermission == .denied
        }
    }

    private func openSettings() {
        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
            openURL(settingsURL)
        }
    }
}

private struct LevelMeter: View {
    let level: Float

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<24) { index in
                let isLit = level.isFinite && level > Float(index) / 24
                Capsule()
                    .fill(isLit ? RecorderPalette.meter : Color.white.opacity(0.14))
                    .frame(height: 8)
            }
        }
    }
}
