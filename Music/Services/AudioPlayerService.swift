//
//  AudioPlayerService.swift
//  Music
//
//  Полностью автономный аудио-движок на AVPlayer:
//    - стриминг прямых аудиоссылок (кандидаты от YouTubeMusicService);
//    - очередь воспроизведения с перемоткой и автопереходом;
//    - фоновое воспроизведение (UIBackgroundModes: audio);
//    - экран блокировки и гарнитура: MPNowPlayingInfoCenter + MPRemoteCommandCenter;
//    - авто-переключение источника, если зеркало не отдало рабочий поток.
//

import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class AudioPlayerService: NSObject, ObservableObject {

    // MARK: Состояние для UI

    @Published private(set) var currentTrack: Track?
    @Published private(set) var queue: [Track] = []
    @Published private(set) var queueIndex = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var isResolving = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var currentTime: TimeInterval = 0
    /// Текст последней ошибки воспроизведения (nil — ошибки нет).
    @Published var playbackError: String?

    // MARK: Внутреннее состояние

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?

    private var streamCandidates: [URL] = []
    private var candidateIndex = 0
    private var resolveTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

    private var artwork: MPMediaItemArtwork?
    private var artworkCache: [String: UIImage] = [:]

    private var streamResolver: ((String) async throws -> [URL])?
    private var historyRecorder: ((Track) -> Void)?

    private var isSeekInProgress = false
    private var areRemoteCommandsConfigured = false

    // MARK: Инициализация

    override init() {
        super.init()
        activateAudioSession()
        installTimeObserver()
        observeTimeControlStatus()
        observeInterruptions()
        observeTrackEnd()
        configureRemoteCommands()
    }

    /// Подключает сервисы: резолвер ссылок на аудиопоток и запись истории.
    func configure(streamResolver: @escaping (String) async throws -> [URL],
                   historyRecorder: ((Track) -> Void)?) {
        self.streamResolver = streamResolver
        self.historyRecorder = historyRecorder
    }

    // MARK: Управление воспроизведением

    /// Играет список треков, начиная с указанной позиции.
    func play(tracks: [Track], startingAt index: Int) {
        guard tracks.indices.contains(index), !tracks.isEmpty else { return }
        queue = tracks
        queueIndex = index
        startCurrentTrack()
    }

    /// Играет один трек (очередь из одного элемента).
    func playNow(_ track: Track) {
        play(tracks: [track], startingAt: 0)
    }

    /// Ставит трек играть следующим после текущего.
    func playNext(_ track: Track) {
        if currentTrack == nil {
            playNow(track)
            return
        }
        var updated = queue
        if let existing = updated.firstIndex(where: { $0.videoId == track.videoId }) {
            updated.remove(at: existing)
            if existing < queueIndex { queueIndex -= 1 }
        }
        updated.insert(track, at: min(queueIndex + 1, updated.count))
        queue = updated
    }

    /// Добавляет трек в конец очереди.
    func appendToQueue(_ track: Track) {
        if currentTrack == nil {
            playNow(track)
            return
        }
        guard !queue.contains(where: { $0.videoId == track.videoId }) else { return }
        queue.append(track)
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { resume() }
    }

    func pause() {
        player.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func resume() {
        guard currentTrack != nil else { return }
        activateAudioSession()
        player.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    /// Следующий трек очереди; после последнего — остановка.
    func playNextTrack() {
        guard queueIndex + 1 < queue.count else {
            pause()
            return
        }
        queueIndex += 1
        startCurrentTrack()
    }

    /// Предыдущий трек; если прошло больше 3 секунд — перемотка в начало.
    func playPreviousTrack() {
        if currentTime > 3 || queueIndex == 0 {
            seek(to: 0)
            return
        }
        queueIndex -= 1
        startCurrentTrack()
    }

    func seek(to seconds: TimeInterval) {
        let limit = duration > 0 ? duration : seconds
        let target = max(0, min(seconds, limit))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero)
        currentTime = target
        updateNowPlayingInfo()
    }

    /// Полностью останавливает воспроизведение и очищает очередь.
    func stopPlayback() {
        resolveTask?.cancel()
        watchdogTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isBuffering = false
        isResolving = false
        currentTrack = nil
        queue = []
        queueIndex = 0
        updateNowPlayingInfo()
    }

    // MARK: Запуск текущего трека

    private func startCurrentTrack() {
        guard let track = queue[safe: queueIndex] else { return }

        resolveTask?.cancel()
        watchdogTask?.cancel()

        currentTrack = track
        currentTime = 0
        duration = track.duration ?? 0
        artwork = nil
        isPlaying = false
        isBuffering = false
        isResolving = streamResolver != nil

        activateAudioSession()
        historyRecorder?(track)
        updateNowPlayingInfo()
        loadArtwork(for: track)

        let videoId = track.videoId
        resolveTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let resolver = self.streamResolver else {
                    self.isResolving = false
                    self.playbackError = "Сервис поиска не подключён."
                    return
                }
                let candidates = try await resolver(videoId)
                try Task.checkCancellation()
                self.isResolving = false
                if candidates.isEmpty {
                    self.playbackError = "Не удалось получить аудиопоток. Попробуй сменить зеркало в Настройках."
                } else {
                    self.streamCandidates = candidates
                    self.playCandidate(at: 0)
                }
            } catch is CancellationError {
                return
            } catch {
                self.isResolving = false
                self.playbackError = error.userMessage
            }
        }
    }

    // MARK: Кандидаты потоков

    private func playCandidate(at index: Int) {
        guard streamCandidates.indices.contains(index) else {
            playbackError = "Не удалось воспроизвести трек: все зеркала недоступны. Попробуй сменить инстанс в Настройках."
            return
        }
        candidateIndex = index

        itemStatusObservation?.invalidate()
        let item = AVPlayerItem(url: streamCandidates[index])
        item.preferredForwardBufferDuration = 8

        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch observedItem.status {
                case .readyToPlay:
                    let seconds = observedItem.duration.seconds
                    self.duration = seconds.isFinite && seconds > 0 ? seconds : self.duration
                    self.player.play()
                    self.isPlaying = true
                    self.updateNowPlayingInfo()
                    self.watchdogTask?.cancel()
                case .failed:
                    self.advanceToNextCandidate()
                default:
                    break
                }
            }
        }

        player.replaceCurrentItem(with: item)
        player.play()
        startWatchdog()
    }

    private func advanceToNextCandidate() {
        let next = candidateIndex + 1
        if streamCandidates.indices.contains(next) {
            playCandidate(at: next)
        } else {
            isPlaying = false
            isResolving = false
            playbackError = "Ни один источник аудио не сработал. Попробуй другое зеркало в Настройках или выбери другой трек."
        }
    }

    /// Если поток не «завёлся» за 10 секунд — пробуем следующий источник.
    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }
            self?.advanceIfStillSilent()
        }
    }

    private func advanceIfStillSilent() {
        guard !isPlaying else { return }
        advanceToNextCandidate()
    }

    // MARK: Наблюдение за плеером

    private func installTimeObserver() {
        let interval = CMTime(value: 1, timescale: 2)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, !self.isSeekInProgress else { return }
                let seconds = time.seconds
                self.currentTime = seconds.isFinite && seconds > 0 ? seconds : 0
                self.updateNowPlayingElapsed()
            }
        }
    }

    private func observeTimeControlStatus() {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isBuffering = observedPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
            }
        }
    }

    private func observeTrackEnd() {
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self,
                      let finishedItem = notification.object as? AVPlayerItem,
                      finishedItem === self.player.currentItem else { return }
                self.isPlaying = false
                self.updateNowPlayingElapsed()
                self.playNextTrack()
            }
        }
    }

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard let type = AVAudioSession.InterruptionType(rawValue: rawType ?? 0) else { return }
                switch type {
                case .began:
                    self.pause()
                case .ended:
                    let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
                    let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions ?? 0)
                    if options.contains(.shouldResume) {
                        self.resume()
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    // MARK: Аудиосессия

    private func activateAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Не критично: следующая попытка воспроизведения повторит активацию.
        }
    }

    // MARK: Управление с экрана блокировки / гарнитуры

    private func configureRemoteCommands() {
        guard !areRemoteCommandsConfigured else { return }
        areRemoteCommandsConfigured = true

        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.resume() }
            return .success
        }
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.playNextTrack() }
            return .success
        }
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.playPreviousTrack() }
            return .success
        }
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in self?.seek(to: positionEvent.positionTime) }
            return .success
        }
    }

    // MARK: Now Playing

    private func loadArtwork(for track: Track) {
        guard let urlString = track.thumbnailURL,
              !urlString.isEmpty,
              let url = URL(string: urlString) else { return }

        if let cached = artworkCache[track.videoId] {
            artwork = Self.makeArtwork(from: cached)
            updateNowPlayingInfo()
            return
        }

        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let self else { return }
            if let (data, _) = try? await URLSession.shared.data(from: url),
               let image = UIImage(data: data) {
                guard !Task.isCancelled else { return }
                self.artworkCache[track.videoId] = image
                if self.currentTrack?.videoId == track.videoId {
                    self.artwork = Self.makeArtwork(from: image)
                    self.updateNowPlayingInfo()
                }
            }
        }
    }

    private static func makeArtwork(from image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [:]
        if let track = currentTrack {
            info[MPMediaItemPropertyTitle] = track.title
            info[MPMediaItemPropertyArtist] = track.artist
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
            info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
            //info[MPNowPlayingInfoPropertyQueueCount] = queue.count
            //info[MPNowPlayingInfoPropertyQueueIndex] = queueIndex + 1
            if let artwork {
                info[MPMediaItemPropertyArtwork] = artwork
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func updateNowPlayingElapsed() {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
