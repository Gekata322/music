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

    /// Поиск и аудиопотоки YouTube / YouTube Music (Piped / Invidious / Data API).
    let youTube = YouTubeMusicService()

    /// Локальная медиатека: избранное, история, плейлисты (JSON на устройстве).
    let library = LibraryStore()

    /// Автономный аудио-движок AVPlayer.
    let player = AudioPlayerService()

    /// ИИ-диджей (Gemini / OpenAI-совместимый).
    let aiService = AIDJService()

    private init() {
        let youTubeService = youTube
        let libraryStore = library
        player.configure(
            streamResolver: { videoId in
                try await youTubeService.resolveStreamURLs(videoId: videoId)
            },
            historyRecorder: { track in
                libraryStore.addToHistory(track)
            }
        )
    }
}
