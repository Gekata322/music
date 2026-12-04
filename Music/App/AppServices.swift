//
//  AppServices.swift
//  Music
//
//  Контейнер зависимостей: единые экземпляры сервисов для всего приложения.
//
//  ВНИМАНИЕ: authService (Spotify) пока оставлен для старых экранов
//  (онбординг/настройки), которые переписываются в следующем коммите,
//  и будет удалён вместе с ними.
//

import Foundation

@MainActor
final class AppServices {

    static let shared = AppServices()

    /// ВРЕМЕННО: старая Spotify-авторизация — уходит в следующем коммите.
    let authService = SpotifyAuthService()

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
