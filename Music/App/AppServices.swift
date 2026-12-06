//
//  AppServices.swift
//  Music
//
//  Контейнер зависимостей: единые экземпляры сервисов для всего приложения.
//

import Foundation

@MainActor
final class AppServices {

    static let shared = AppServices()

    /// Поиск и аудиопотоки YouTube / YouTube Music (свой backend / Piped / Invidious / Data API).
    let youTube = YouTubeMusicService()

    /// Локальная медиатека: избранное, история, плейлисты (JSON на устройстве).
    let library = LibraryStore()

    /// Нативный аудио-движок AVPlayer.
    let player = AudioPlayerService()

    /// ИИ-диджей (Gemini / OpenAI-совместимый).
    let aiService = AIDJService()

    /// Оффлайн-кэш прослушанных треков (до 1 ГБ, LRU) на диске устройства.
    let audioCache = AudioCacheService()

    /// Статистика прослушивания: включения, время звучания, топ треков
    /// (JSON на устройстве, никуда не отправляется).
    let stats = ListeningStatsService()

    /// Пинг «Сервера аудио» каждые 4 минуты, пока приложение на переднем плане:
    /// Render/Koyeb усыпляет инстанс без трафика, и без прогрева первый Play
    /// ждал бы пробуждение сервера до минуты.
    private lazy var keepAlive = BackendKeepAlive(youTube: youTube)

    private init() {
        let youTubeService = youTube
        let libraryStore = library
        player.configure(
            streamResolver: { videoId in
                // Быстрый путь: свой сервер ({backend}/play/{id}) — сервер сам
                // отдаёт поток с поддержкой Range. Если сервер не задан,
                // основной резолвер сам вернёт зеркала.
                try await youTubeService.resolveStreamURLs(videoId: videoId)
            },
            fallbackStreamResolver: { videoId in
                // Резерв: зеркала нужны только когда сервер задан, но не отвечает —
                // без сервера основной резолвер уже возвращает зеркала.
                guard youTubeService.hasBackend else { return [] }
                return try await youTubeService.resolveMirrorStreamURLs(videoId: videoId)
            },
            historyRecorder: { track in
                libraryStore.addToHistory(track)
            },
            stats: stats,
            audioCache: audioCache,
            prefetcher: { track in
                // На ~70% текущего трека заранее извлекаем следующий на сервере —
                // переключение очереди происходит без паузы на извлечение.
                Task { await youTubeService.prefetchStream(videoId: track.videoId) }
            }
        )
        keepAlive.start()
    }
}
