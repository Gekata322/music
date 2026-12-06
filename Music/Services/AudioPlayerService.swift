//
//  AudioPlayerService.swift
//  Music
//
//  Нативный аудио-движок на AVPlayer — без WKWebView и YouTube IFrame API.
//    - играет аудио напрямую по URL: свой сервер {backendURL}/play/{videoId}
//      (сервер отдаёт поток сам, с поддержкой Range) или прямые ссылки зеркал
//      Piped/Invidious;
//    - оффлайн-кэш: треки, уже звучавшие через сервер, сохраняются на диск
//      (AudioCacheService, до 1 ГБ LRU) и при повторном включении играют
//      мгновенно — локальный файл, без сети и без сервера;
//    - предзагрузка очереди: пока играет текущий трек, следующий целиком
//      докачивается в оффлайн-кэш устройства — переключение происходит
//      мгновенно с локального файла; трек за ним (+2) заранее извлекается
//      на сервере на ~70% текущего; треки, добавленные в очередь «руками»
//      («Следующим»), качаются сразу; обложка следующего трека тоже
//      скачивается заранее — Now Playing показывает её мгновенно;
//    - таймаут старта адаптивный: холодный Render просыпается до минуты,
//      поэтому кандидату своего сервера даётся 60 секунд, зеркалам — 15;
//    - кандидаты потока пробуются по очереди: сбой или таймаут старта —
//      переключение на следующий URL, затем на резервный резолвер (зеркала);
//    - фоновое воспроизведение (UIBackgroundModes: audio), Now Playing на
//      экране блокировки (обложка в максимальном разрешении), команды
//      гарнитуры через MPRemoteCommandCenter;
//    - автопереход к следующему треку по окончании currentItem,
//      с включённым повтором — трек начинается заново;
//    - статистика прослушивания: первое реальное звучание трека считается
//      «включением», каждые 0.5 с реального звука добавляются в статистику —
//      паузы, буферизация и неудачные запуски в счёт не идут.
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
    /// Повтор текущего трека: по окончании он начинается заново.
    @Published private(set) var isRepeatTrackEnabled = false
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
    /// NSCache автоматически выгружает обложки при нехватке памяти: длинная
    /// сессия с предзагрузкой не раздувает RAM (каждая maxres-обложка ~3-4 МБ).
    private let artworkCache = NSCache<NSString, UIImage>()
    /// Задача и счётчик предзагрузки обложек очереди (отдельно от обложки
    /// текущего трека, чтобы не отменять друг друга).
    private var artworkPrefetchTask: Task<Void, Never>?
    private var prefetchedArtworkIds: Set<String> = []

    private var streamResolver: ((String) async throws -> [URL])?
    private var fallbackStreamResolver: ((String) async throws -> [URL])?
    private var historyRecorder: ((Track) -> Void)?

    /// Статистика прослушивания (подключается из AppServices).
    private var stats: ListeningStatsService?

    /// Оффлайн-кэш прослушанных треков (подключается из AppServices).
    private var audioCache: AudioCacheService?
    /// Прогрев серверного кэша для треков очереди (AppServices).
    private var prefetcher: ((Track) -> Void)?

    private var areRemoteCommandsConfigured = false
    private var isPausedByUser = false
    /// Включение текущего трека уже отмечено в статистике (один раз на запуск).
    private var didRecordPlayForCurrentTrack = false

    /// Кандидаты аудио-URL текущего трека и индекс текущей попытки.
    private var streamCandidates: [URL] = []
    private var streamCandidateIndex = 0
    private var usedFallbackResolver = false
    private var lastAttemptFailure: String?

    /// Прогрев сервера для треков +1/+2 уже выполнен для текущего воспроизведения.
    private var didPrefetchNext = false
    /// Следующий трек очереди уже запущен на докачку в оффлайн-кэш устройства.
    private var didPreloadNext = false
    /// Треки, фон-докачка которых в оффлайн-кэш уже запущена.
    private var cachingVideoIds: Set<String> = []

    /// Таймаут старта по умолчанию — для зеркал и локальных файлов.
    private let defaultStartTimeout: TimeInterval = 15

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
                   historyRecorder: ((Track) -> Void)?,
                   stats: ListeningStatsService? = nil,
                   audioCache: AudioCacheService? = nil,
                   prefetcher: ((Track) -> Void)? = nil) {
        self.streamResolver = streamResolver
        self.fallbackStreamResolver = fallbackStreamResolver
        self.historyRecorder = historyRecorder
        self.stats = stats
        self.audioCache = audioCache
        self.prefetcher = prefetcher
    }

    // MARK: Настройка AVPlayer

    private func setupPlayer() {
        let newPlayer = AVPlayer()
        // Старт без ожидания полного буфера: воспроизведение начинается, как
        // только пришли первые данные — трек включается почти мгновенно.
        // Возможная краткая подгрузка в середине трека менее заметна, чем
        // лишние секунды ожидания перед стартом.
        newPlayer.automaticallyWaitsToMinimizeStalling = false

        // Периодический наблюдатель времени — один на весь жизненный цикл плеера.
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let seconds = time.seconds
                if seconds.isFinite, seconds >= 0 {
                    self.currentTime = seconds
                    self.updateNowPlayingElapsed()
                    self.recordListenTick()
                    self.prefetchNextTrackIfDue()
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
        // Трек следующий в очереди — целиком докачиваем его в оффлайн-кэш
        // устройства (заодно прогревается сервер), чтобы переключение
        // произошло мгновенно, с локального файла.
        preloadIntoCache(track)
    }

    func appendToQueue(_ track: Track) {
        if currentTrack == nil {
            playNow(track)
            return
        }
        guard !queue.contains(where: { $0.videoId == track.videoId }) else { return }
        queue.append(track)
        // Если добавленный трек стал следующим в очереди — качаем его целиком
        // в оффлайн-кэш; дальние треки достаточно прогреть на сервере.
        if queue.count - 1 == queueIndex + 1 {
            preloadIntoCache(track)
        } else {
            prefetchTrack(track)
        }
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

    /// Переключает повтор текущего трека.
    func toggleRepeat() {
        isRepeatTrackEnabled.toggle()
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
        didPrefetchNext = false
        didPreloadNext = false
        didRecordPlayForCurrentTrack = false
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
        didPrefetchNext = false
        didPreloadNext = false
        didRecordPlayForCurrentTrack = false

        historyRecorder?(track)
        updateNowPlayingInfo()
        loadArtwork(for: track)

        // Мгновенный путь: трек уже в оффлайн-кэше — играем локальный файл
        // без сети, без сервера и без ожидания извлечения потока.
        if let cachedURL = audioCache?.cachedFile(for: track.videoId) {
            isResolving = false
            streamCandidates = [cachedURL]
            streamCandidateIndex = 0
            beginPlaybackAttempt()
            return
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                // Быстрый путь: свой сервер ({backend}/play/{id}), иначе зеркала.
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
                self?.handleTrackEnd()
            }
        }

        player?.replaceCurrentItem(with: item)
        player?.play()
    }

    /// Трек доиграл до конца: с включённым повтором начинаем его заново,
    /// иначе переходим к следующему треку очереди.
    private func handleTrackEnd() {
        guard isRepeatTrackEnabled else {
            playNextTrack()
            return
        }
        seek(to: 0)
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

    /// Звук пошёл — снимаем все «грузовые» состояния и в фоне наполняем
    /// оффлайн-кэш: текущий трек и следующий в очереди.
    private func markPlaying() {
        startTimeoutTask?.cancel()
        isResolving = false
        isBuffering = false
        isPlaying = true
        playbackError = nil
        recordPlayIfNeeded()
        updateNowPlayingInfo()
        cacheCurrentTrackIfNeeded()
        preloadNextQueueTrack()
    }

    /// Первое реальное звучание трека — отмечаем «включение» в статистике:
    /// один раз на запуск трека; пауза/продолжение, возврат после прерывания
    /// и повтор трека повторным включением не считаются. Трек, который так
    /// и не заиграл (сбой или таймаут кандидата), в счётчик не попадает.
    private func recordPlayIfNeeded() {
        guard let stats, let track = currentTrack, !didRecordPlayForCurrentTrack else { return }
        didRecordPlayForCurrentTrack = true
        stats.recordPlay(track)
    }

    /// Тик периодического наблюдателя (0.5 с): звук реально идёт
    /// (timeControlStatus == .playing) — добавляем пол-секунды в статистику.
    /// Пауза, буферизация и stalled-состояния в время прослушивания не идут.
    private func recordListenTick() {
        guard let stats, let track = currentTrack,
              player?.timeControlStatus == .playing else { return }
        stats.addListenTime(0.5, for: track)
    }

    /// Текущий трек играет с сервера — докачиваем его в оффлайн-кэш в фоне,
    /// чтобы следующий запуск открылся мгновенно и без сети.
    private func cacheCurrentTrackIfNeeded() {
        guard let audioCache, let track = currentTrack else { return }
        guard streamCandidateIndex < streamCandidates.count else { return }
        let url = streamCandidates[streamCandidateIndex]
        // Кэшируем только потоки своего сервера: локальный файл уже в кэше,
        // а прямые ссылки зеркал — разовые и ненадёжные для докачки.
        guard !url.isFileURL, url.path.contains("/play/") else { return }
        guard !cachingVideoIds.contains(track.videoId) else { return }
        guard audioCache.cachedFile(for: track.videoId) == nil else { return }
        cachingVideoIds.insert(track.videoId)
        let videoId = track.videoId
        Task { [weak self] in
            defer { self?.cachingVideoIds.remove(videoId) }
            do {
                let (tempURL, _) = try await URLSession.shared.download(from: url)
                self?.audioCache?.storeDownloadedFile(at: tempURL, for: videoId)
            } catch {
                // Не критично: оффлайн-копия появится при следующем прослушивании.
            }
        }
    }

    /// Следующий трек очереди целиком докачивается в оффлайн-кэш устройства,
    /// пока играет текущий: когда очередь до него дойдёт, AVPlayer откроет
    /// локальный файл — мгновенно, без сети, сервера и паузы. Загрузка идёт
    /// через тот же {backend}/play/{id}, поэтому сервер параллельно прогревается.
    /// С включённым повтором следующий трек не качаем: он не понадобится,
    /// пока играет текущий.
    private func preloadNextQueueTrack() {
        guard !didPreloadNext, isPlaying, !isRepeatTrackEnabled else { return }
        didPreloadNext = true
        guard let next = queue[safe: queueIndex + 1] else { return }
        preloadIntoCache(next)
    }

    /// Фоновая докачка трека в оффлайн-кэш устройства: резолвим URL и скачиваем
    /// файл целиком (одновременно это прогревает сервер — извлечение готово).
    /// Ошибки глушатся: предзагрузка никогда не ломает воспроизведение.
    private func preloadIntoCache(_ track: Track) {
        // Обложка качается заранее: при переключении Now Playing покажет
        // максимальное разрешение мгновенно, без сетевой паузы.
        prefetchArtwork(for: track)
        guard let audioCache, let resolver = streamResolver else { return }
        guard audioCache.cachedFile(for: track.videoId) == nil else { return }
        guard !cachingVideoIds.contains(track.videoId) else { return }
        cachingVideoIds.insert(track.videoId)
        let videoId = track.videoId
        Task { [weak self] in
            defer { self?.cachingVideoIds.remove(videoId) }
            guard let url = (try? await resolver(videoId))?.first, !url.isFileURL else { return }
            do {
                let (tempURL, _) = try await URLSession.shared.download(from: url)
                self?.audioCache?.storeDownloadedFile(at: tempURL, for: videoId)
            } catch {
                // Не критично: трек доиграет из сети, кэш появится при следующем прослушивании.
            }
        }
    }

    /// Прогрев очереди на ~70% текущего трека: сервер заранее извлекает треки,
    /// стоящие следом (+1 и +2). Трек +1 к этому моменту обычно уже качается
    /// в оффлайн-кэш устройства (запущен при старте текущего) — его не дублируем.
    /// При включённом повторе ничего не прогреваем: следующий трек не
    /// понадобится, пока играет текущий.
    private func prefetchNextTrackIfDue() {
        guard !didPrefetchNext, isPlaying, !isRepeatTrackEnabled, duration > 0 else { return }
        guard currentTime >= duration * 0.7 else { return }
        didPrefetchNext = true
        for offset in 1...2 {
            guard let upcoming = queue[safe: queueIndex + offset] else { break }
            guard !cachingVideoIds.contains(upcoming.videoId) else { continue }
            prefetchTrack(upcoming)
        }
    }

    /// Дальний прогрев: сервер извлекает трек заранее (GET /stream), чтобы к
    /// моменту переключения прямая ссылка уже была в серверном кэше (2 часа).
    /// Ошибки глушатся внутри prefetcher-замыкания и в prefetchStream.
    private func prefetchTrack(_ track: Track) {
        guard audioCache?.cachedFile(for: track.videoId) == nil else { return }
        prefetcher?(track)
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

    /// Кандидат не заиграл за отведённое время — переходим к следующему.
    /// Холодному серверу (пробуждение Render до минуты + каскад извлечения
    /// yt-dlp → pytubefix → SoundCloud) даём 60 секунд, зеркалам — 15,
    /// локальному файлу — 10.
    private func timeout(for url: URL) -> TimeInterval {
        if url.isFileURL { return 10 }
        if url.path.contains("/play/") { return 60 }
        return defaultStartTimeout
    }

    private func armStartTimeout(for url: URL) {
        startTimeoutTask?.cancel()
        let limit = timeout(for: url)
        startTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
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
        if let cached = artworkCache.object(forKey: track.videoId as NSString) {
            artwork = Self.makeArtwork(from: cached)
            updateNowPlayingInfo()
            return
        }

        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let self else { return }
            if let image = await self.fetchArtworkImage(for: track) {
                guard !Task.isCancelled else { return }
                self.artworkCache.setObject(image, forKey: track.videoId as NSString)
                if self.currentTrack?.videoId == track.videoId {
                    self.artwork = Self.makeArtwork(from: image)
                    self.updateNowPlayingInfo()
                }
            }
        }
    }

    /// Обложка трека из очереди скачивается заранее (вместе с фон-докачкой
    /// самого трека): когда очередь до него дойдёт, Now Playing сразу покажет
    /// картинку в максимальном разрешении, без сетевой паузы. Ошибки глушатся —
    /// предзагрузка не ломает воспроизведение.
    private func prefetchArtwork(for track: Track) {
        guard prefetchedArtworkIds.insert(track.videoId).inserted else { return }
        guard artworkCache.object(forKey: track.videoId as NSString) == nil else { return }
        artworkPrefetchTask?.cancel()
        artworkPrefetchTask = Task { [weak self] in
            guard let self, let image = await self.fetchArtworkImage(for: track) else { return }
            guard !Task.isCancelled else { return }
            self.artworkCache.setObject(image, forKey: track.videoId as NSString)
        }
    }

    /// Скачивает обложку для Now Playing: сначала максимальное разрешение
    /// (maxresdefault 1280×720 / SoundCloud t500x500), при неудаче или серой
    /// заглушке 120×90 — исходная ссылка.
    private func fetchArtworkImage(for track: Track) async -> UIImage? {
        let originalURL = track.thumbnailURL.flatMap(URL.init(string:))
        if let highResURL = track.highResThumbnailURL,
           highResURL != originalURL,
           let (data, _) = try? await URLSession.shared.data(from: highResURL),
           let image = UIImage(data: data),
           image.size.width >= 200 {
            return image
        }
        guard let originalURL,
              let (data, _) = try? await URLSession.shared.data(from: originalURL) else { return nil }
        return UIImage(data: data)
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
