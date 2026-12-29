import AVFoundation
import Combine
import SwiftUI
import UIKit

@main
@MainActor
struct AntiJamRecorderApp: App {
    @StateObject private var recorder = RecorderController()
    @StateObject private var library = RecordingLibraryModel()
    @StateObject private var playback = RecordingPlayback()
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = AppTab.record

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                NavigationStack {
                    RecorderHome(recorder: recorder, playback: playback) {
                        tab = .library
                    }
                }
                .tabItem { Label("录音", systemImage: "waveform") }
                .tag(AppTab.record)

                NavigationStack {
                    RecordingLibrary(recorder: recorder, model: library, playback: playback, isVisible: tab == .library)
                }
                .tabItem { Label("录音记录", systemImage: "tray") }
                .tag(AppTab.library)
            }
            .tint(RecorderPalette.label)
            .onChange(of: tab) { tab in
                if tab == .record {
                    playback.suspend()
                } else {
                    Task { await library.refresh() }
                }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                if recorder.phase == .idle {
                    await recorder.recover()
                }
                guard !Task.isCancelled else { return }
                await library.refresh()
            }
            .onChange(of: recorder.lastFinished?.id) { _ in
                Task { await library.refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: RunLoop.main)) { notification in
                let value = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if value == AVAudioSession.InterruptionType.began.rawValue {
                    playback.interrupt()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification).receive(on: RunLoop.main)) { notification in
                let value = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                if value == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    playback.interrupt()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereLostNotification).receive(on: RunLoop.main)) { _ in
                playback.mediaServicesLost()
            }
        }
    }

    private enum AppTab: Hashable {
        case record, library
    }
}

enum RecorderPalette {
    static let label = Color(uiColor: .label)
    static let background = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let counter = Color(red: 0.08, green: 0.10, blue: 0.12)
    static let record = Color(red: 0.73, green: 0.15, blue: 0.17)
    static let meter = Color(red: 1.00, green: 0.42, blue: 0.43)
}

enum RecordingDisplay {
    static func time(_ duration: TimeInterval) -> String {
        let bounded = duration.isFinite ? min(max(duration, 0), Double(Int32.max)) : 0
        let seconds = Int(bounded)
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    static func spokenTime(_ duration: TimeInterval) -> String {
        let bounded = duration.isFinite ? min(max(duration, 0), Double(Int32.max)) : 0
        let seconds = Int(bounded)
        if seconds >= 3600 {
            return "\(seconds / 3600) 小时 \(seconds / 60 % 60) 分 \(seconds % 60) 秒"
        }
        return "\(seconds / 60) 分 \(seconds % 60) 秒"
    }

    static func state(_ value: String) -> String {
        switch value {
        case "complete": return "已保存"
        case "partial": return "部分保全"
        case "recovered": return "已恢复"
        default: return "状态待核对"
        }
    }
}
