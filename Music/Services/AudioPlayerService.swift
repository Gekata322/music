//
//  AudioPlayerService.swift
//  Music
//
//  Нативный аудио-движок на AVPlayer — без WKWebView и YouTube IFrame API.
//    - играет аудио напрямую по URL: свой сервер {backendURL}/play/{videoId}
//      (HTTP 302 на аудиопоток) или прямые ссылки зеркал Piped/Invidious;
//    - кандидаты потока пробуются по очереди: сбой или таймаут старта —
//      переключение на следующий URL, затем на резервный резолвер (зеркала);
//    - фоновое воспроизведение (UIBackgroundModes: audio), Now Playing на
//      экране блокировки, команды гарнитуры через MPRemoteCommandCenter;
//    - автопереход к следующему треку по окончании currentItem.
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
    @Published var playbackError: String?

    // MARK: Внутреннее состояние

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserver: Any?
    private var itemObservations: [NSKeyValueObservation] = []
    private var playerTimeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?

    private var startTimeoutTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    private var artwork: MPMediaItemArtwork?
    private var artworkCache: [String: UIImage] = [:]

    private var streamResolver: ((String) async throws -> [URL])?
    private var fallbackStreamResolver: ((String) async throws -> [URL])?
    private var historyRecorder: ((Track) -> Void)?

    private var areRemoteCommandsConfigured = false
    private var isPausedByUser = false

    /// Кандидаты аудио-URL текущего трека и индекс текущей попытки.
    private var streamCandidates: [URL] = []
    private var streamCandidateIndex = 0
    private var usedFallbackResolver = false
    private var lastAttemptFailure: String?

    /// Сколько секунд даём кандидату начать играть, прежде чем пробовать следующий.
    private let startTimeout: TimeInterval = 15

    private static let streamFailureMessage =
        "Не удалось получить аудиопоток ни с одного источника. Если задан сервер аудио — проверь его адрес в Настройках; иначе проверь сеть и зеркала."

    // MARK: Инициализация

    override init() {
        super.init()
        activateAudioSession()
        setupPlayer()
        observeInterruptions()
        observeRouteChanges()
        configureRemoteCommands()
    }

    func configure(streamResolver: @escaping (String) async throws -> [URL],
                   fallbackStreamResolver: ((String) async throws -> [URL])? = nil,
                   historyRecorder: ((Track) -> Void)?) {
        self.streamResolver = streamResolver
        self.fallbackStreamResolver = fallbackStreamResolver
        self.historyRecorder = historyRecorder
    }

    // MARK: Настройка AVPlayer

    private func setupPlayer() {
        let newPlayer = AVPlayer()
        newPlayer.automaticallyWaitsToMinimizeStalling = true

        // Периодический наблюдатель времени — один на весь жизненный цикл плеера.
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let seconds = time.seconds
                if seconds.isFinite, seconds >= 0 {
                    self.currentTime = seconds
                    self.updateNowPlayingElapsed()
                }
            }
        }

        // timeControlStatus есть только у AVPlayer (у AVPlayerItem такого свойства
        // нет): следим за плеером один раз за весь его жизненный цикл. Здесь
        // узнаём, что звук реально пошёл (снимаем таймаут старта), и что идёт
        // буферизация.
        playerTimeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self, observedPlayer === self.player else { return }
                switch observedPlayer.timeControlStatus {
                case .playing:
                    self.markPlaying()
                case .waitingToPlayAtSpecifiedRate:
                    if !self.isPlaying { self.isBuffering = true }
                case .paused:
                    break
                @unknown default:
                    break
                }
            }
        }

        player = newPlayer
    }

    // MARK: Управление воспроизведением

    func play(tracks: [Track], startingAt index: Int) {
        guard tracks.indices.contains(index), !tracks.isEmpty else { return }
        queue = tracks
        queueIndex = index
        startCurrentTrack()
    }

    func playNow(_ track: Track) {
        play(tracks: [track], startingAt: 0)
    }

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
        isPausedByUser = true
        player?.pause()
        isPlaying = false
        isBuffering = false
        updateNowPlayingInfo()
    }

    func resume() {
        guard currentTrack != nil else { return }
        activateAudioSession()
        isPausedByUser = false
        player?.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func playNextTrack() {
        guard queueIndex + 1 < queue.count else {
            pause()
            return
        }
        queueIndex += 1
        startCurrentTrack()
    }

    func playPreviousTrack() {
        if currentTime > 3 || queueIndex == 0 {
            seek(to: 0)
            return
        }
        queueIndex -= 1
        startCurrentTrack()
    }

    func seek(to seconds: TimeInterval) {
        guard let player else { return }
        let limit = duration > 0 ? duration : seconds
        let target = max(0, min(seconds, limit))
        let time = CMTime(seconds: target, preferredTimescale: 600)
        currentTime = target
        updateNowPlayingInfo()
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.currentTime = target
                self?.updateNowPlayingElapsed()
            }
        }
    }

    func stopPlayback() {
        startTimeoutTask?.cancel()
        detachItemObservers()
        player?.replaceCurrentItem(with: nil)
        playerItem = nil
        streamCandidates = []
        streamCandidateIndex = 0
        isPlaying = false
        isBuffering = false
        isResolving = false
        isPausedByUser = false
        currentTrack = nil
        queue = []
        queueIndex = 0
        currentTime = 0
        duration = 0
        updateNowPlayingInfo()
    }

    // MARK: Запуск текущего трека

    private func startCurrentTrack() {
        guard let track = queue[safe: queueIndex] else { return }

        startTimeoutTask?.cancel()

        currentTrack = track
        currentTime = 0
        duration = track.duration ?? 0
        artwork = nil
        playbackError = nil
        isPlaying = false
        isBuffering = false
        isResolving = true
        isPausedByUser = false
        streamCandidates = []
        streamCandidateIndex = 0
        usedFallbackResolver = false
        lastAttemptFailure = nil

        historyRecorder?(track)
        updateNowPlayingInfo()
        loadArtwork(for: track)

        Task { [weak self] in
            guard let self else { return }
            do {
                // Быстрый путь: свой сервер (/play/{id} — мгновенный 302), иначе зеркала.
                let urls = try await self.streamResolver?(track.videoId) ?? []
                guard self.currentTrack?.videoId == track.videoId else { return } // трек сменился
                guard !urls.isEmpty else {
                    self.finishWithError(Self.streamFailureMessage)
                    return
                }
                self.streamCandidates = urls
                self.streamCandidateIndex = 0
                self.isResolving = false
                self.beginPlaybackAttempt()
            } catch {
                guard self.currentTrack?.videoId == track.videoId else { return }
                self.finishWithError(error.userMessage)
            }
        }
    }

    // MARK: Кандидаты аудиопотока

    /// Пробует текущего кандидата: создаёт AVPlayerItem и ждёт начала звука.
    private func beginPlaybackAttempt() {
        guard streamCandidateIndex < streamCandidates.count else {
            tryFallbackResolver()
            return
        }

        let url = streamCandidates[streamCandidateIndex]
        isBuffering = true
        attachItem(for: url)
        armStartTimeout(for: url)
    }

    private func attachItem(for url: URL) {
        detachItemObservers()

        let item = AVPlayerItem(url: url)
        playerItem = item

        let statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self, observedItem === self.playerItem else { return }
                switch observedItem.status {
                case .readyToPlay:
                    self.player?.play()
                    self.loadItemDuration(observedItem)
                case .failed:
                    self.advanceToNextCandidate(reason: observedItem.error?.localizedDescription)
                default:
                    break
                }
            }
        }

        // Начало звука и буферизация отслеживаются через AVPlayer.timeControlStatus
        // (наблюдатель создаётся один раз в setupPlayer) — у AVPlayerItem такого
        // свойства нет, поэтому на item остаётся только статус загрузки.
        itemObservations = [statusObservation]

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.playNextTrack()
            }
        }

        player?.replaceCurrentItem(with: item)
        player?.play()
    }

    private func detachItemObservers() {
        itemObservations.forEach { $0.invalidate() }
        itemObservations = []
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func loadItemDuration(_ item: AVPlayerItem) {
        let asset = item.asset
        Task { [weak self] in
            var seconds: Double?
            do {
                // Метод load(_:) есть у AVAsset (iOS 15+), у AVPlayerItem его нет.
                let cmDuration = try await asset.load(.duration)
                if cmDuration.isNumeric, cmDuration.seconds.isFinite, cmDuration.seconds > 0 {
                    seconds = cmDuration.seconds
                }
            } catch {
                seconds = nil
            }
            guard let self else { return }
            if let seconds, self.duration <= 0 {
                self.duration = seconds
                self.updateNowPlayingInfo()
            }
        }
    }

    /// Звук пошёл — снимаем все «грузовые» состояния.
    private func markPlaying() {
        startTimeoutTask?.cancel()
        isResolving = false
        isBuffering = false
        isPlaying = true
        playbackError = nil
        updateNowPlayingInfo()
    }

    private func advanceToNextCandidate(reason: String?) {
        startTimeoutTask?.cancel()
        if let reason, !reason.isEmpty {
            lastAttemptFailure = reason
        }
        streamCandidateIndex += 1
        beginPlaybackAttempt()
    }

    /// Прямые кандидаты исчерпаны — пробуем резервный резолвер (зеркала).
    private func tryFallbackResolver() {
        guard !usedFallbackResolver,
              let fallback = fallbackStreamResolver,
              let track = currentTrack else {
            finishWithError(Self.streamFailureMessage)
            return
        }
        usedFallbackResolver = true
        isResolving = true
        isBuffering = false

        Task { [weak self] in
            guard let self else { return }
            do {
                let urls = try await fallback(track.videoId)
                guard self.currentTrack?.videoId == track.videoId else { return }
                guard !urls.isEmpty else {
                    self.finishWithError(Self.streamFailureMessage)
                    return
                }
                self.streamCandidates = urls
                self.streamCandidateIndex = 0
                self.isResolving = false
                self.beginPlaybackAttempt()
            } catch {
                guard self.currentTrack?.videoId == track.videoId else { return }
                self.finishWithError(error.userMessage)
            }
        }
    }

    /// Кандидат не заиграл за startTimeout секунд — переходим к следующему.
    private func armStartTimeout(for url: URL) {
        startTimeoutTask?.cancel()
        let timeout = startTimeout
        startTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            } catch {
                return // задачу отменили — кандидат уже играет
            }
            guard let self else { return }
            guard !self.isPausedByUser, !self.isPlaying, !self.isResolving else { return }
            self.advanceToNextCandidate(reason: "Таймаут старта (\(url.host ?? "сервер"))")
        }
    }

    private func finishWithError(_ message: String) {
        startTimeoutTask?.cancel()
        detachItemObservers()
        player?.replaceCurrentItem(with: nil)
        playerItem = nil
        isResolving = false
        isBuffering = false
        isPlaying = false

        var text = message
        if let lastAttemptFailure, !lastAttemptFailure.isEmpty {
            text += "\n\nПричина: \(lastAttemptFailure)"
        }
        playbackError = text
        updateNowPlayingInfo()
    }

    // MARK: Прерывания и смена аудиовыхода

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

    private func observeRouteChanges() {
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let rawType = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard let reason = AVAudioSession.RouteChangeReason(rawValue: rawType ?? 0) else { return }
                if reason == .oldDeviceUnavailable {
                    // Наушники отключили — останавливаем, чтобы не играть вслух.
                    self.pause()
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
            // Повторится при следующем запуске трека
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
