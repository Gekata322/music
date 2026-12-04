//
//  AudioPlayerService.swift
//  Music
//
//  Аудио-движок на базе встроенного YouTube IFrame Player API (WKWebView):
//    - воспроизведение по videoId через https://www.youtube.com с корректным Referer;
//    - WKWebView не скрыт через isHidden (iOS WebKit не запускает медиа в hidden view);
//    - таймаут загрузки 12 сек и автоматический переход к следующему треку;
//    - фоновое воспроизведение (UIBackgroundModes: audio) + экран блокировки.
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

    // MARK: Настройка WKWebView (не hidden, за пределами экрана)

    private func setupWebView() {
        let contentController = WKUserContentController()
        contentController.add(self, name: "ytBridge")

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        // Важно: isHidden = false, иначе iOS WebKit замораживает загрузку и автоплей медиа.
        // Размещаем фрейм 320x180 за пределами видимой области экрана.
        let wv = WKWebView(frame: CGRect(x: -500, y: -500, width: 320, height: 180), configuration: config)
        wv.navigationDelegate = self
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.isUserInteractionEnabled = false

        attachWebViewToWindow(wv)
        self.webView = wv
        loadPlayerHTML()
    }

    private func attachWebViewToWindow(_ wv: WKWebView) {
        guard wv.superview == nil else { return }
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = scene.windows.first {
            window.addSubview(wv)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak wv] in
                guard let self, let wv else { return }
                self.attachWebViewToWindow(wv)
            }
        }
    }

    private func loadPlayerHTML() {
        let originURL = "https://www.youtube.com"
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
          <meta name="viewport" content="width=device-width, initial-scale=1.0">
          <style>html, body { margin:0; padding:0; background:#000; overflow:hidden; }</style>
        </head>
        <body>
          <div id="player"></div>
          <script>
            var player;
            var apiLoaded = false;

            function postMsg(obj) {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ytBridge) {
                window.webkit.messageHandlers.ytBridge.postMessage(obj);
              }
            }

            var tag = document.createElement('script');
            tag.src = "https://www.youtube.com/iframe_api";
            tag.onerror = function() {
              postMsg({ type: 'error', code: -2 });
            };
            var firstScriptTag = document.getElementsByTagName('script')[0];
            firstScriptTag.parentNode.insertBefore(tag, firstScriptTag);

            function onYouTubeIframeAPIReady() {
              apiLoaded = true;
              player = new YT.Player('player', {
                height: '180',
                width: '320',
                playerVars: {
                  'playsinline': 1,
                  'autoplay': 1,
                  'controls': 0,
                  'rel': 0,
                  'fs': 0,
                  'modestbranding': 1,
                  'origin': '\(originURL)'
                },
                events: {
                  'onReady': function(e) {
                    postMsg({ type: 'ready' });
                  },
                  'onStateChange': function(e) {
                    var dur = player.getDuration ? player.getDuration() : 0;
                    postMsg({ type: 'state', state: e.data, duration: dur || 0 });
                  },
                  'onError': function(e) {
                    postMsg({ type: 'error', code: e.data });
                  }
                }
              });
            }

            function loadTrack(id) {
              if (player && player.loadVideoById) {
                player.loadVideoById({ videoId: id, startSeconds: 0 });
                setTimeout(function() {
                  if (player && player.playVideo) player.playVideo();
                }, 250);
              }
            }
            function playTrack() { if (player && player.playVideo) player.playVideo(); }
            function pauseTrack() { if (player && player.pauseVideo) player.pauseVideo(); }
            function seekTrack(sec) { if (player && player.seekTo) player.seekTo(sec, true); }
            function pollTime() {
              if (player && player.getCurrentTime && player.getPlayerState) {
                var st = player.getPlayerState();
                if (st === 1) {
                  var cur = player.getCurrentTime() || 0;
                  var dur = player.getDuration() || 0;
                  postMsg({ type: 'time', currentTime: cur, duration: dur });
                }
              }
            }
          </script>
        </body>
        </html>
        """
        webView?.loadHTMLString(html, baseURL: URL(string: originURL))
    }

    // MARK: WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.handleLoadFailure("Ошибка загрузки плеера: \(error.localizedDescription)")
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.handleLoadFailure("Нет доступа к YouTube: \(error.localizedDescription)")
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
            if let pending = pendingVideoId {
                pendingVideoId = nil
                evalJS("loadTrack('\(sanitizeJS(pending))')")
            }

        case "state":
            let state = payload["state"] as? Int ?? -1
            let dur = payload["duration"] as? Double ?? 0
            if dur > 0 { duration = dur }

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
            case -1, 5: // UNSTARTED / CUED — подталкиваем запуск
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
            if code == -2 {
                playbackError = "Не удалось загрузить скрипт YouTube. Проверь интернет или VPN."
            } else if code == 101 || code == 150 || code == 152 {
                playbackError = "Владелец запретил встраивание этого ролика (код \(code)). Выбери другую версию трека (Audio / Topic)."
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
            evalJS("loadTrack('\(sanitizeJS(track.videoId))')")
        } else {
            pendingVideoId = track.videoId
            loadPlayerHTML()
        }

        startLoadTimeout(for: track.videoId)
    }

    /// Если за 12 секунд трек не начал играть — снимаем бесконечный спиннер и показываем причину.
    private func startLoadTimeout(for videoId: String) {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.currentTrack?.videoId == videoId, !self.isPlaying else { return }
            self.isResolving = false
            self.isBuffering = false
            if !self.isPlayerReady {
                self.playbackError = "YouTube IFrame API не ответил за 12 сек. Проверь подключение к интернету."
            } else {
                self.playbackError = "Не удалось запустить трек за 12 сек. Попробуй другую версию трека (Audio / Topic)."
            }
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

