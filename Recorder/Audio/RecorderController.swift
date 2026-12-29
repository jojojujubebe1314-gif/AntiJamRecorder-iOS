import AVFoundation
import Foundation
import SwiftUI
import UIKit

enum RecorderPhase: Equatable {
    case idle, starting, recording, paused, interrupted, finishing
}

@MainActor
final class RecorderController: ObservableObject {
    @Published private(set) var phase: RecorderPhase = .idle
    @Published private(set) var level: Float = 0
    @Published private(set) var elapsed: TimeInterval = 0
    @Published var message: String?
    @Published private(set) var lastFinished: RecordingSession?
    @Published private(set) var isRecovering = false
    @Published private(set) var pendingEvidence = Set<UUID>()

    private let root: URL
    private let queue = DispatchQueue(label: "com.clearvoice.recorder.disk", qos: .userInitiated)
    private let evidenceQueue = DispatchQueue(label: "com.clearvoice.recorder.evidence", qos: .utility)
    private let audio = AVAudioSession.sharedInstance()
    private var run: RecordingHandle?
    private var engine: AVAudioEngine?
    private var pipe: CapturePipe?
    private var route = ""
    private var observers: [NSObjectProtocol] = []
    private var configObserver: NSObjectProtocol?
    private var watchdog: DispatchSourceTimer?
    private var interruptionAllowsResume = false
    private var waitingForInterruptionEnd = false
    private var mediaServicesAvailable = true
    private var backgroundSave: UIBackgroundTaskIdentifier = .invalid

    init(root: URL = RecordingSession.recordingsRoot) {
        self.root = root
        watch(AVAudioSession.interruptionNotification) { controller, note in
            controller.interruption(note)
        }
        watch(AVAudioSession.routeChangeNotification) { controller, _ in
            controller.routeChanged()
        }
        watch(AVAudioSession.mediaServicesWereLostNotification) { controller, _ in
            controller.mediaServicesChanged(available: false)
        }
        watch(AVAudioSession.mediaServicesWereResetNotification) { controller, _ in
            controller.mediaServicesChanged(available: true)
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        watchdog?.cancel()
    }

    func start() async {
        guard phase == .idle, !isRecovering else { return }
        guard mediaServicesAvailable else {
            message = "正在等待系统音频服务恢复，请稍后重试。"
            return
        }
        phase = .starting
        message = nil
        elapsed = 0
        level = 0
        lastFinished = nil
        waitingForInterruptionEnd = false
        interruptionAllowsResume = false
        let requested = Date()
        guard await Self.microphonePermission() else {
            phase = .idle
            message = "麦克风未获授权。可在系统设置中允许本应用使用麦克风。"
            return
        }

        do {
            let root = self.root
            run = try await onDisk { try RecordingHandle(root: root, requested: requested) }
            try openInput()
        } catch {
            if run != nil {
                finish(requested: nil, reason: "无法启动麦克风：" + error.localizedDescription)
            } else {
                phase = .idle
                message = error.localizedDescription
            }
        }
    }

    func pause() {
        guard phase == .recording else { return }
        let request = Date()
        phase = .paused
        interruptionAllowsResume = false
        closeInput(deactivate: true)
        let ended = Date()
        enqueue { run in
            _ = run.addEvent("pause_requested", "用户请求暂停", at: request)
            return run.pause(state: "paused", kind: "capture_paused", detail: "已暂停收音", at: ended, gap: false)
        }
    }

    func resume() {
        guard phase == .paused || phase == .interrupted else { return }
        guard mediaServicesAvailable else {
            message = "正在等待系统音频服务恢复，请稍后重试。"
            return
        }
        interruptionAllowsResume = false
        waitingForInterruptionEnd = false
        enqueue { $0.addEvent("resume_requested", "用户请求继续录音") }
        resumeInput()
    }

    func stop() {
        guard phase == .recording || phase == .paused || phase == .interrupted else { return }
        finish(requested: Date(), reason: nil)
    }

    func mark() {
        guard phase == .recording else { return }
        let requested = Date()
        enqueue { $0.addEvent("bookmark", "用户添加标记", at: requested) }
    }

    func recover() async {
        guard phase == .idle, !isRecovering else { return }
        isRecovering = true
        defer { isRecovering = false }
        let root = self.root
        do {
            let (report, deferred) = try await onDisk {
                let report = try RecordingRecovery.scan(root: root)
                let justRecovered = Set(report.sessions.map(\.id))
                let finalized = try RecordingSession.loadAll(in: root)
                let deferred = finalized.filter { session in
                    !justRecovered.contains(session.id) && EvidenceStore.isDeferredSealCandidate(session)
                }
                return (report, deferred)
            }
            for session in report.sessions where session.state == "recovered" && !session.segments.isEmpty {
                scheduleEvidence(for: session)
            }
            for session in deferred {
                scheduleEvidence(for: session, mode: .deferred)
            }
            if let warning = report.warnings.first {
                message = warning
            } else if !report.sessions.isEmpty {
                message = "已检查上次未完成的录音，结果可在录音列表查看。"
            }
        } catch {
            message = "恢复检查失败：" + error.localizedDescription
        }
    }

    private func openInput() throws {
        guard let run, mediaServicesAvailable else { throw PCMFileError.format }
        do {
            // Xcode 26 renamed this option. Both SDK names select Bluetooth HFP input.
            #if compiler(>=6.2)
            let bluetoothInput: AVAudioSession.CategoryOptions = .allowBluetoothHFP
            #else
            let bluetoothInput: AVAudioSession.CategoryOptions = .allowBluetooth
            #endif
            try audio.setCategory(.playAndRecord, mode: .measurement, options: bluetoothInput)
            try audio.setActive(true)
            let active = AVAudioEngine()
            let node = active.inputNode
            let device = node.inputFormat(forBus: 0)
            let output = node.outputFormat(forBus: 0)
            guard device.sampleRate > 0, device.channelCount > 0, audio.isInputAvailable else {
                throw PCMFileError.format
            }
            let format = try PCMFormat(sampleRate: output.sampleRate, channels: Int(output.channelCount))
            guard [.pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32].contains(output.commonFormat) else {
                throw PCMFileError.format
            }
            let route = inputRoute()
            let source = audio.currentRoute.inputs.map(\.portName).joined(separator: "、")
            let detail = "\(source.isEmpty ? "系统麦克风" : source) · \(format.sampleRate) Hz · \(format.channels) 声道 · PCM16"
            let token = UUID()
            let ingress = CapturePipe(
                queue: queue, run: run, format: format,
                onProgress: { [weak self] level, elapsed in
                    DispatchQueue.main.async {
                        guard let self, self.captureToken == token, self.phase == .recording else { return }
                        self.level = level
                        self.elapsed = elapsed
                    }
                },
                onFailure: { [weak self] error in
                    DispatchQueue.main.async {
                        guard let self, self.captureToken == token else { return }
                        self.finish(requested: nil, reason: error.localizedDescription)
                    }
                }
            )
            captureToken = token
            self.route = route
            engine = active
            pipe = ingress
            node.installTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, time in
                ingress.receive(buffer, at: time)
            }
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: active, queue: nil
            ) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.captureToken == token else { return }
                    self.routeChanged(force: true)
                }
            }
            let started = Date()
            enqueue { $0.beginSegment(detail, at: started) }
            active.prepare()
            try active.start()
            phase = .recording
            message = nil
            startWatchdog()
        } catch {
            closeInput(deactivate: true)
            throw error
        }
    }

    private var captureToken: UUID?

    private func closeInput(deactivate: Bool, engineAvailable: Bool = true) {
        captureToken = nil
        watchdog?.cancel()
        watchdog = nil
        pipe?.close()
        pipe = nil
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if engineAvailable, let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        level = 0
        if deactivate, mediaServicesAvailable {
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func finish(requested: Date?, reason: String?) {
        guard phase != .finishing, let finishingRun = run else { return }
        let runID = finishingRun.id
        phase = .finishing
        interruptionAllowsResume = false
        beginBackgroundSave()
        closeInput(deactivate: true, engineAvailable: mediaServicesAvailable)
        let ended = Date()
        queue.async { [weak self] in
            var (session, problem) = finishingRun.withRun { run in
                let session = run.stop(requested: requested, captureEnded: ended, failureMessage: reason)
                return (session, run.failure)
            }
            let pending = RecordingRecovery.hasPendingPCM(for: session)
            if pending {
                do {
                    let report = try RecordingRecovery.inspect(directory: session.directory)
                    if let recovered = report.sessions.first { session = recovered }
                    if let warning = report.warnings.first { problem = warning }
                } catch {
                    problem = "录音残件已保留，恢复待重试：" + error.localizedDescription
                }
            }
            let finished = session
            let failure = problem
            DispatchQueue.main.async {
                guard let self, self.run?.id == runID else { return }
                self.run = nil
                self.lastFinished = finished
                self.elapsed = finished.duration
                self.phase = .idle
                self.endBackgroundSave()
                if let failure {
                    self.message = failure
                } else if finished.segments.isEmpty {
                    self.message = "没有可播放音频，详情保留了停止回执。"
                } else if finished.state == "partial" {
                    self.message = "已保存收到的音频，详情记录了本次中断。"
                }
                if !finished.segments.isEmpty && (finished.state == "recovered" || !pending) {
                    self.scheduleEvidence(for: finished)
                }
            }
        }
    }

    private func resumeInput() {
        do {
            try openInput()
        } catch {
            phase = .interrupted
            let detail = "暂时无法重新打开麦克风：" + error.localizedDescription
            message = detail
            enqueue {
                $0.pause(state: "interrupted", kind: "input_gap", detail: detail, at: Date(), gap: true)
            }
        }
    }

    private func interruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber,
              let type = AVAudioSession.InterruptionType(rawValue: raw.uintValue) else { return }
        switch type {
        case .began:
            guard !waitingForInterruptionEnd,
                  phase == .recording || phase == .paused || phase == .interrupted else { return }
            waitingForInterruptionEnd = true
            let now = Date()
            if phase == .recording {
                phase = .interrupted
                interruptionAllowsResume = true
                closeInput(deactivate: false)
                message = "系统中断了录音，已保留此前的音频。"
                enqueue {
                    $0.pause(state: "interrupted", kind: "interruption_began",
                             detail: "系统中断收音", at: now, gap: true)
                }
            } else {
                enqueue { $0.addEvent("interruption_began", "暂停期间系统占用麦克风", at: now) }
            }
        case .ended:
            let hadInterruption = waitingForInterruptionEnd
            waitingForInterruptionEnd = false
            guard hadInterruption, phase == .interrupted || phase == .paused else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: raw?.uintValue ?? 0).contains(.shouldResume)
            let restart = phase == .interrupted && shouldResume && interruptionAllowsResume
            interruptionAllowsResume = false
            enqueue {
                $0.addEvent("interruption_ended", restart ? "系统允许继续录音，将创建新段" : "系统中断结束，等待用户继续")
            }
            if restart {
                resumeInput()
            } else if phase == .interrupted {
                message = "系统中断结束，点继续开始新的一段。"
            }
        @unknown default: break
        }
    }

    private func inputRoute() -> String {
        audio.currentRoute.inputs.map(\.uid).joined(separator: "\u{001F}")
    }

    private func routeChanged(force: Bool = false) {
        guard phase == .recording, route != inputRoute() || (force && engine?.isRunning == false) else { return }
        phase = .interrupted
        closeInput(deactivate: false)
        let date = Date()
        enqueue {
            $0.pause(state: "interrupted", kind: "route_changed",
                     detail: "录音输入或系统音频格式改变，已在分段边界保存", at: date, gap: true)
        }
        resumeInput()
    }

    private func mediaServicesChanged(available: Bool) {
        mediaServicesAvailable = available
        interruptionAllowsResume = false
        waitingForInterruptionEnd = false
        guard phase == .recording || phase == .paused || phase == .interrupted else { return }
        if phase != .paused { phase = .interrupted }
        closeInput(deactivate: false, engineAvailable: false)
        let kind = available ? "media_services_reset" : "media_services_lost"
        let detail = available ? "音频服务已重置，点继续开始新的一段。" : "系统音频服务不可用，已保留已收到的音频。"
        message = detail
        let state = phase == .paused ? "paused" : "interrupted"
        enqueue { $0.pause(state: state, kind: kind, detail: detail, at: Date(), gap: state == "interrupted") }
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2, repeating: .seconds(1), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self, self.phase == .recording, let pipe = self.pipe, pipe.idleFor >= 5 else { return }
            self.finish(requested: nil, reason: "麦克风超过 5 秒未送出采样，已结束本次采集。")
        }
        watchdog = timer
        timer.resume()
    }

    private func watch(_ name: Notification.Name,
                       handle: @escaping @MainActor (RecorderController, Notification) -> Void) {
        let observer = NotificationCenter.default.addObserver(forName: name, object: audio, queue: nil) { [weak self] note in
            DispatchQueue.main.async {
                guard let self else { return }
                handle(self, note)
            }
        }
        observers.append(observer)
    }

    private func enqueue(_ visit: @escaping @Sendable (RecordingRun) -> String?) {
        guard let current = run else { return }
        let runID = current.id
        queue.async { [weak self] in
            let (problem, elapsed) = current.withRun { run in
                (visit(run) ?? run.failure, run.elapsed)
            }
            DispatchQueue.main.async {
                guard let self, self.run?.id == runID, self.phase != .finishing else { return }
                self.elapsed = max(self.elapsed, elapsed)
                if let problem { self.finish(requested: nil, reason: problem) }
            }
        }
    }

    private func onDisk<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private func scheduleEvidence(for session: RecordingSession, mode: EvidenceStore.SealMode = .finalization) {
        guard pendingEvidence.insert(session.id).inserted else { return }
        evidenceQueue.async { [weak self] in
            let issue: String?
            do {
                try EvidenceStore.seal(session, mode: mode)
                issue = nil
            } catch {
                issue = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingEvidence.remove(session.id)
                guard let issue, self.phase == .idle else { return }
                self.message = "录音已保留，本地存证生成失败：" + issue
            }
        }
    }

    private func beginBackgroundSave() {
        guard backgroundSave == .invalid else { return }
        backgroundSave = UIApplication.shared.beginBackgroundTask(withName: "Finish Recording") { [weak self] in
            DispatchQueue.main.async { self?.endBackgroundSave() }
        }
    }

    private func endBackgroundSave() {
        guard backgroundSave != .invalid else { return }
        let saved = backgroundSave
        backgroundSave = .invalid
        UIApplication.shared.endBackgroundTask(saved)
    }

    private static func microphonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            if #available(iOS 17, *) {
                AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
            } else {
                AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
            }
        }
    }
}
