//
//  AppServices.swift
//  Music
//
//  Контейнер зависимостей: единые экземпляры сервисов для всего приложения.
//  Создаётся один раз при первом обращении к AppServices.shared.
//

import Foundation

@MainActor
final class AppServices {

    static let shared = AppServices()

    /// Авторизация Spotify (PKCE, Keychain).
    let authService = SpotifyAuthService()

    /// Web API Spotify (медиатека, плеер, плейлисты).
    lazy var apiService = SpotifyAPIService(authService: authService)

    /// ИИ-диджей (Gemini / OpenAI-совместимый).
    let aiService = AIDJService()

    private init() {}
}
