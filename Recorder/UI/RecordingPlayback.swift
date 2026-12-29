import AVFoundation
import Combine
import Foundation

@MainActor
final class RecordingPlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var index = 0
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isAudition = false
    @Published private(set) var message: String?

    private var session: RecordingSession?
    private var player: AVAudioPlayer?
    private var monitor: Task<Void, Never>?
    private var ownsAudioSession = false

    func attach(_ session: RecordingSession) {
        if self.session?.id == session.id { return }
        suspend()
        self.session = session
        player = nil
        isAudition = false
        index = 0
        position = 0
        duration = session.segments.first.map(Self.length) ?? 0
        message = nil
    }

    func detach(_ id: UUID) {
        guard session?.id == id else { return }
        suspend()
        player = nil
        session = nil
        isAudition = false
        index = 0
        position = 0
        duration = 0
        message = nil
    }

    func toggle() {
        if isPlaying {
            suspend()
        } else {
            play()
        }
    }

    func suspend() {
        pauseTransport()
        releaseAudioSession()
    }

    private func pauseTransport() {
        if let player, isPlaying {
            player.pause()
            position = player.currentTime
        }
        isPlaying = false
        stopMonitoring()
    }

    func interrupt() {
        guard isPlaying else { return }
        suspend()
        message = "播放已中断。你可以重新开始播放。"
    }

    func mediaServicesLost() {
        guard session != nil, player != nil else { return }
        suspend()
        player = nil
        isAudition = false
        message = "系统音频服务中断。恢复后可以重新播放。"
    }

    func select(_ index: Int) {
        guard let session, session.segments.indices.contains(index), self.index != index else { return }
        let continuePlaying = isPlaying
        changeSegment(to: index, in: session)
        if continuePlaying { play() }
    }

    func seek(to offset: TimeInterval) {
        guard offset.isFinite else { return }
        let target = min(max(offset, 0), duration)
        player?.currentTime = target
        position = target
    }

    func seekToEvent(at offset: TimeInterval) {
        guard let session, !session.segments.isEmpty, offset.isFinite else { return }
        let continuePlaying = isPlaying
        var remaining = max(0, offset)
        for (index, segment) in session.segments.enumerated() {
            let length = Self.length(segment)
            if remaining < length || index == session.segments.count - 1 {
                let changed = index != self.index
                if changed { changeSegment(to: index, in: session) }
                seek(to: remaining)
                if changed, continuePlaying { play() }
                return
            }
            remaining -= length
        }
    }

    @discardableResult
    func audition(_ url: URL, sessionID: UUID, segmentIndex: Int) throws -> Bool {
        guard session?.id == sessionID, index == segmentIndex else { return false }
        let preview = try AVAudioPlayer(contentsOf: url)
        let wasPlaying = isPlaying
        pauseTransport()
        let original = player
        let originalPosition = position
        let originalDuration = duration
        player = preview
        preview.delegate = self
        isAudition = true
        if play() { return true }

        let reason = message ?? "无法播放试听。"
        player = original
        isAudition = false
        duration = originalDuration
        position = originalPosition
        if wasPlaying { play() }
        throw PreviewPlaybackError(reason: reason)
    }

    func useOriginal(sessionID: UUID) {
        guard let session, session.id == sessionID, isAudition, session.segments.indices.contains(index) else { return }
        let wasPlaying = isPlaying
        pauseTransport()
        player = nil
        isAudition = false
        duration = Self.length(session.segments[index])
        seek(to: position)
        if wasPlaying { play() }
    }

    static func length(_ segment: RecordingSegment) -> TimeInterval {
        guard segment.sampleRate.isFinite, segment.sampleRate > 0, segment.frames > 0 else { return 0 }
        return Double(segment.frames) / segment.sampleRate
    }

    private func changeSegment(to index: Int, in session: RecordingSession) {
        suspend()
        player = nil
        isAudition = false
        self.index = index
        position = 0
        duration = Self.length(session.segments[index])
        message = nil
    }

    @discardableResult
    private func play() -> Bool {
        guard let session, session.segments.indices.contains(index) else { return false }
        message = nil
        do {
            let audioPlayer: AVAudioPlayer
            if let player {
                audioPlayer = player
            } else {
                let url = try session.url(for: session.segments[index])
                audioPlayer = try AVAudioPlayer(contentsOf: url)
                audioPlayer.delegate = self
                player = audioPlayer
            }

            duration = audioPlayer.duration
            let audioSession = AVAudioSession.sharedInstance()
            if !ownsAudioSession {
                try audioSession.setCategory(.playback, mode: .default)
                try audioSession.setActive(true)
                ownsAudioSession = true
            }

            if position >= duration { position = 0 }
            audioPlayer.currentTime = position
            guard audioPlayer.play() else {
                message = "无法播放此分段。"
                releaseAudioSession()
                return false
            }
            isPlaying = true
            startMonitoring()
            return true
        } catch {
            releaseAudioSession()
            message = "无法播放此分段。\(error.localizedDescription)"
            return false
        }
    }

    private func releaseAudioSession() {
        guard ownsAudioSession else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        ownsAudioSession = false
    }

    private func startMonitoring() {
        stopMonitoring()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self, let player = self.player, self.isPlaying else { return }
                if player.isPlaying {
                    self.position = player.currentTime
                }
            }
        }
    }

    private func stopMonitoring() {
        monitor?.cancel()
        monitor = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let identity = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            self?.didFinish(identity, successfully: flag)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let identity = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            self?.didFinish(identity, successfully: false)
        }
    }

    private func didFinish(_ identity: ObjectIdentifier, successfully: Bool) {
        guard isPlaying, let player, ObjectIdentifier(player) == identity else { return }
        isPlaying = false
        stopMonitoring()
        guard successfully else {
            player.stop()
            self.player = nil
            isAudition = false
            releaseAudioSession()
            message = "此分段读取失败。你可以切换到另一分段。"
            return
        }
        position = duration
        if let session, session.segments.indices.contains(index + 1) {
            self.player = nil
            isAudition = false
            index += 1
            position = 0
            duration = Self.length(session.segments[index])
            play()
        } else {
            releaseAudioSession()
        }
    }

    private struct PreviewPlaybackError: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
}
