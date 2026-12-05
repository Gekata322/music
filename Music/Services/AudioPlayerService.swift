//
//  AudioPlayerService.swift
//  Music
//
//  Аудио-движок на базе встроенного YouTube IFrame Player API (WKWebView):
//    - привязка WKWebView к UIWindow поверх или через SwiftUI-мост, гарантирующая инициализацию WebContent;
//    - загрузка плеера по HTTPS (GitHub Pages) + фоллбэк на встроенный HTML при недоступности сети;
//    - живой статус загрузки и точная диагностика ошибок вместо бесконечного спиннера.
//

import AVFoundation
import MediaPlayer
import UIKit
import WebKit

@MainActor
final class AudioPlayerService: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {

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

    private var webView: WKWebView?
    private var isPlayerReady = false
    private var isPageLoaded = false
    private var pendingVideoId: String?

    private var progressTimer: Timer?
    private var loadTimeoutTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?

    private var artwork: MPMediaItemArtwork?
    private var artworkCache: [String: UIImage] = [:]

    private var streamResolver: ((String) async throws -> [URL])?
    private var historyRecorder: ((Track) -> Void)?

    private var areRemoteCommandsConfigured = false
    private var lastJSLog: String = "инициализация"

    private let playerPageURL = URL(string: "https://gekata322.github.io/music/player.html")!

    // MARK: Инициализация

    override init() {
        super.init()
        activateAudioSession()
        setupWebView()
        startProgressTimer()
        observeInterruptions()
        configureRemoteCommands()
    }

    func configure(streamResolver: @escaping (String) async throws -> [URL],
                   historyRecorder: ((Track) -> Void)?) {
        self.streamResolver = streamResolver
        self.historyRecorder = historyRecorder
    }

    // MARK: Настройка WKWebView

    private func setupWebView() {
        let contentController = WKUserContentController()
        contentController.add(self, name: "ytBridge")

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        // Размещаем WKWebView поверх в углу экрана с прозрачностью 0.02 (не сзади rootView,
        // иначе iOS считает слой перекрытым и приостанавливает рендеринг WebContent).
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 250, height: 150), configuration: config)
        wv.navigationDelegate = self
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.alpha = 0.02
        wv.isUserInteractionEnabled = false

        self.webView = wv
        attachWebViewToWindow(wv)
        loadPlayerPage()
    }

    private func attachWebViewToWindow(_ wv: WKWebView) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeWindow = scenes
            .flatMap(\.windows)
            .first(where: { $0.isKeyWindow }) ?? scenes.flatMap(\.windows).first

        if let window = activeWindow {
            if wv.superview !== window {
                window.addSubview(wv)
            }
            window.bringSubviewToFront(wv)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak wv] in
                guard let self, let wv else { return }
                self.attachWebViewToWindow(wv)
            }
        }
    }

    private func loadPlayerPage() {
        isPlayerReady = false
        isPageLoaded = false
        lastJSLog = "загрузка player.html"
        var request = URLRequest(url: playerPageURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 12
        webView?.load(request)
    }

    // MARK: WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPageLoaded = true
            self.lastJSLog = "HTML загружен, ждём YouTube API"
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.handleLoadFailure("Ошибка загрузки страницы плеера: \(error.localizedDescription)")
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.handleLoadFailure("Не открывается GitHub Pages: \(error.localizedDescription)")
        }
    }

    private func handleLoadFailure(_ message: String) {
        loadTimeoutTask?.cancel()
        isResolving = false
        isBuffering = false
        isPlaying = false
        playbackError = message
    }

    // MARK: WKScriptMessageHandler (события от YouTube)

    nonisolated func userContentController(_ userContentController: WKUserContentController,
                                       didReceive message: WKScriptMessage) {
        guard message.name == "ytBridge",
              let dict = message.body as? [String: Any],
              let type = dict["type"] as? String else { return }

        Task { @MainActor [weak self] in
            self?.handleJSMessage(type: type, payload: dict)
        }
    }

    private func handleJSMessage(type: String, payload: [String: Any]) {
        switch type {
        case "ready":
            isPlayerReady = true
            lastJSLog = "YouTube API готов"
            let targetId = pendingVideoId ?? currentTrack?.videoId
            pendingVideoId = nil
            if let id = targetId {
                lastJSLog = "запуск видео \(id)"
                evalJS("loadTrack('\(sanitizeJS(id))')")
            }

        case "state":
            let state = payload["state"] as? Int ?? -1
            let dur = payload["duration"] as? Double ?? 0
            if dur > 0 { duration = dur }
            lastJSLog = "состояние плеера: \(state)"

            switch state {
            case 1: // PLAYING
                loadTimeoutTask?.cancel()
                isResolving = false
                isBuffering = false
                isPlaying = true
                playbackError = nil
                updateNowPlayingInfo()
            case 2: // PAUSED
                isBuffering = false
                isPlaying = false
                updateNowPlayingInfo()
            case 3: // BUFFERING
                isBuffering = true
            case 0: // ENDED
                loadTimeoutTask?.cancel()
                isPlaying = false
                isBuffering = false
                updateNowPlayingElapsed()
                playNextTrack()
            case -1, 5: // UNSTARTED / CUED
                evalJS("playTrack()")
            default:
                break
            }

        case "time":
            loadTimeoutTask?.cancel()
            isResolving = false
            isBuffering = false
            if !isPlaying { isPlaying = true }
            if let cur = payload["currentTime"] as? Double, cur.isFinite {
                currentTime = cur
            }
            if let dur = payload["duration"] as? Double, dur.isFinite, dur > 0 {
                duration = dur
            }
            updateNowPlayingElapsed()

        case "error":
            loadTimeoutTask?.cancel()
            let code = payload["code"] as? Int ?? 0
            isResolving = false
            isBuffering = false
            isPlaying = false
            if code == 101 || code == 150 || code == 152 {
                playbackError = "Правообладатель запретил встраивание (код \(code)). Попробуй аудио-версию (Audio / Topic)."
            } else {
                playbackError = "Ошибка YouTube плеера (код \(code)). Попробуй другой трек."
            }

        default:
            break
        }
    }

    private func evalJS(_ script: String) {
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    private func sanitizeJS(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
             .replacingOccurrences(of: "'", with: "\\'")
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
        evalJS("pauseTrack()")
        isPlaying = false
        updateNowPlayingInfo()
    }

    func resume() {
        guard currentTrack != nil else { return }
        activateAudioSession()
        evalJS("playTrack()")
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
        let limit = duration > 0 ? duration : seconds
        let target = max(0, min(seconds, limit))
        evalJS("seekTrack(\(target))")
        currentTime = target
        updateNowPlayingInfo()
    }

    func stopPlayback() {
        loadTimeoutTask?.cancel()
        evalJS("pauseTrack()")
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

        loadTimeoutTask?.cancel()

        if let wv = webView {
            attachWebViewToWindow(wv)
        }

        currentTrack = track
        currentTime = 0
        duration = track.duration ?? 0
        artwork = nil
        playbackError = nil
        isPlaying = false
        isBuffering = true
        isResolving = true

        activateAudioSession()
        historyRecorder?(track)
        updateNowPlayingInfo()
        loadArtwork(for: track)

        if isPlayerReady {
            lastJSLog = "команда loadTrack(\(track.videoId))"
            evalJS("loadTrack('\(sanitizeJS(track.videoId))')")
        } else {
            pendingVideoId = track.videoId
            if webView?.isLoading != true {
                loadPlayerPage()
            }
        }

        startLoadTimeout(for: track.videoId)
    }

    private func startLoadTimeout(for videoId: String) {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.currentTrack?.videoId == videoId, !self.isPlaying else { return }
            self.isResolving = false
            self.isBuffering = false
            self.playbackError = "Таймаут (этап: \(self.lastJSLog)). Проверь интернет или VPN для YouTube."
        }
    }

    // MARK: Таймер прогресса и прерывания

    private func startProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, (self.isPlaying || self.isBuffering) else { return }
                self.evalJS("pollTime()")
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
            // Повторится при следующем запуске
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

