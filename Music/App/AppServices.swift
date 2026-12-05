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

    private init() {
        let youTubeService = youTube
        let libraryStore = library
        player.configure(
            streamResolver: { videoId in
                // Быстрый путь: свой сервер ({backend}/play/{id} — мгновенный 302).
                // Если сервер не задан — основной резолвер сам вернёт зеркала.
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
            }
        )
    }
}
