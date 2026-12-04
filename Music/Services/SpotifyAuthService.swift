//
//  SpotifyAuthService.swift
//  Music
//
//  Авторизация Spotify: OAuth 2.0 Authorization Code Flow with PKCE.
//  Client Secret в приложении не хранится и не используется.
//
//  Поток:
//  1. Генерируем code_verifier (base64url) и code_challenge = BASE64URL(SHA256(verifier)).
//  2. Открываем ASWebAuthenticationSession с challenge, state и scopes.
//  3. Spotify редиректит на musicplayer://callback?code=...&state=...
//  4. Проверяем state, меняем код на токены (POST /api/token, grant_type=authorization_code).
//  5. Токены кладём в Keychain; access token обновляется автоматически по refresh-токену.
//

import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

// MARK: - Ошибки авторизации

enum SpotifyAuthError: Error, LocalizedError {
    case missingClientID
    case userCancelled
    case invalidCallbackURL
    case stateMismatch
    case missingCodeVerifier
    case notAuthenticated
    case tokenRequestFailed(status: Int, message: String)
    case profileRequestFailed(status: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .missingClientID:
            return "Не указан Spotify Client ID. Добавь его на экране «Медиатека и Настройки»."
        case .userCancelled:
            return "Авторизация отменена."
        case .invalidCallbackURL:
            return "Spotify вернул некорректный ответ авторизации."
        case .stateMismatch:
            return "Параметр state не совпал — ответ мог быть подменён. Попробуй войти снова."
        case .missingCodeVerifier:
            return "Внутренняя ошибка PKCE: code_verifier потерян."
        case .notAuthenticated:
            return "Нет активной сессии Spotify. Требуется вход."
        case .tokenRequestFailed(let status, let message):
            return "Spotify не выдал токен (HTTP \(status)): \(message)"
        case .profileRequestFailed(let status, let message):
            return "Не удалось загрузить профиль Spotify (HTTP \(status)): \(message)"
        }
    }
}

// MARK: - Сервис

@MainActor
final class SpotifyAuthService: NSObject, ObservableObject {

    // MARK: Константы OAuth

    private let authorizationEndpoint = URL(string: "https://accounts.spotify.com/authorize")!
    private let tokenEndpoint = URL(string: "https://accounts.spotify.com/api/token")!
    private let profileEndpoint = URL(string: "https://api.spotify.com/v1/me")!

    /// Должен ПОСИМВОЛЬНО совпадать с Redirect URI в Spotify Dashboard
    /// и URL Scheme в Info.plist (Шаг 1). Меняешь здесь — меняй везде.
    private let redirectURI = "musicplayer://callback"
    private let callbackScheme = "musicplayer"

    private let scopes: [String] = [
        "user-read-private",             // профиль + тип подписки
        "user-library-read",             // сохранённые треки
        "playlist-read-private",         // плейлисты пользователя
        "playlist-modify-public",        // создание/изменение публичных плейлистов
        "playlist-modify-private",       // создание/изменение приватных плейлистов
        "user-top-read",                 // топ-треки
        "user-read-playback-state",      // текущее состояние плеера
        "user-read-currently-playing",   // текущий трек
        "user-modify-playback-state"     // play/pause/next/queue
    ]

    // MARK: Ключи Keychain

    private enum KeychainKey {
        static let clientID = "spotify.client_id"
        static let accessToken = "spotify.access_token"
        static let refreshToken = "spotify.refresh_token"
        static let tokenExpiry = "spotify.token_expiry"   // TimeInterval (сек, от 1970)
    }

    // MARK: Состояние для UI

    @Published private(set) var isAuthenticated = false
    @Published private(set) var isAuthenticating = false
    @Published private(set) var userProfile: SpotifyUserProfile?

    var hasPremium: Bool { userProfile?.hasPremium ?? false }

    /// Client ID, сохранённый на экране настроек.
    var storedClientID: String? {
        keychain.string(forKey: KeychainKey.clientID)
    }

    // MARK: Внутреннее состояние

    private let keychain: KeychainStore
    private let urlSession: URLSession

    private var webAuthSession: ASWebAuthenticationSession?
    private var pendingCodeVerifier: String?
    private var pendingState: String?

    private var cachedAccessToken: String?
    private var cachedTokenExpiry: Date?

    // MARK: Init

    init(keychain: KeychainStore = .shared, urlSession: URLSession = .shared) {
        self.keychain = keychain
        self.urlSession = urlSession
        super.init()
    }

    // MARK: - Публичный API

    /// Сохраняет Client ID (вызывается из SettingsView перед входом).
    func saveClientID(_ clientID: String) {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        try? keychain.setString(trimmed, forKey: KeychainKey.clientID)
    }

    /// Полный вход: PKCE-авторизация в системном окне + обмен кода на токены.
    func authenticate() async throws {
        guard let clientID = storedClientID, !clientID.isEmpty else {
            throw SpotifyAuthError.missingClientID
        }

        isAuthenticating = true
        defer { isAuthenticating = false }

        // 1. PKCE: verifier (43-128 символов) и challenge (S256)
        let codeVerifier = Self.generateCodeVerifier()
        let codeChallenge = Self.codeChallenge(for: codeVerifier)
        let state = Self.generateState()
        pendingCodeVerifier = codeVerifier
        pendingState = state

        // 2. URL авторизации
        var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state)
        ]
        guard let authURL = components?.url else {
            throw SpotifyAuthError.invalidCallbackURL
        }

        // 3. Системное окно входа Spotify
        let callbackURL: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: callbackScheme
            ) { callbackURL, error in
                if let error = error as? ASWebAuthenticationSessionError,
                   error.code == .canceledLogin {
                    continuation.resume(throwing: SpotifyAuthError.userCancelled)
                } else if let error = error {
                    continuation.resume(throwing: error)
                } else if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else {
                    continuation.resume(throwing: SpotifyAuthError.invalidCallbackURL)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            self.webAuthSession = session   // держим сильную ссылку, пока окно открыто
            session.start()
        }

        // 4. Разбор callback: код + проверка state (защита от CSRF)
        let callbackComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)
        let returnedState = callbackComponents?.queryItems?.first(where: { $0.name == "state" })?.value
        guard returnedState == pendingState else {
            throw SpotifyAuthError.stateMismatch
        }
        guard let code = callbackComponents?.queryItems?.first(where: { $0.name == "code" })?.value else {
            throw SpotifyAuthError.invalidCallbackURL
        }
        guard let verifier = pendingCodeVerifier else {
            throw SpotifyAuthError.missingCodeVerifier
        }

        // 5. Обмен кода на токены
        let tokens = try await requestTokens(parameters: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": clientID,
            "code_verifier": verifier
        ])

        pendingCodeVerifier = nil
        pendingState = nil

        persist(tokens: tokens)
        cachedAccessToken = tokens.accessToken
        cachedTokenExpiry = Date().addingTimeInterval(TimeInterval(tokens.expiresIn))
        isAuthenticated = true

        // 6. Профиль: сразу узнаём product (premium/free) и имя
        userProfile = try? await fetchUserProfile()
    }

    /// Восстановление сессии при запуске приложения (по refresh-токену из Keychain).
    func restoreSessionIfNeeded() async {
        guard !isAuthenticated else { return }
        guard keychain.string(forKey: KeychainKey.refreshToken) != nil else { return }

        do {
            _ = try await getValidAccessToken()
            isAuthenticated = true
            if userProfile == nil {
                userProfile = try? await fetchUserProfile()
            }
        } catch {
            // refresh-токен отозван или истёк — чистим сессию
            clearSession()
        }
    }

    /// Возвращает действующий access token, обновляя его при необходимости.
    /// Единственная точка получения токена для всех остальных сервисов.
    func getValidAccessToken() async throws -> String {
        let now = Date()

        // 1. Кэш в памяти (с запасом 60 секунд)
        if let token = cachedAccessToken,
           let expiry = cachedTokenExpiry,
           expiry.timeIntervalSince(now) > 60 {
            return token
        }

        // 2. Кэш в Keychain (после перезапуска приложения).
        // ВАЖНО: TimeInterval(String) — failable-инициализатор, поэтому сначала
        // распаковываем число, и только потом строим Date (она не-optional).
        if let token = keychain.string(forKey: KeychainKey.accessToken),
           let expiryString = keychain.string(forKey: KeychainKey.tokenExpiry),
           let expirySeconds = TimeInterval(expiryString) {
            let expiry = Date(timeIntervalSince1970: expirySeconds)
            if expiry.timeIntervalSince(now) > 60 {
                cachedAccessToken = token
                cachedTokenExpiry = expiry
                return token
            }
        }

        // 3. Обновление по refresh-токену
        return try await refreshAccessToken()
    }

    /// Принудительно обновляет access token (SpotifyAPIService вызывает это при 401).
    func forceTokenRefresh() async throws -> String {
        cachedAccessToken = nil
        cachedTokenExpiry = nil
        keychain.removeValue(forKey: KeychainKey.accessToken)
        keychain.removeValue(forKey: KeychainKey.tokenExpiry)
        return try await getValidAccessToken()
    }

    /// Добавляет Bearer-заголовок к запросу. Используется SpotifyAPIService (Шаг 3).
    func authorizedRequest(_ request: URLRequest) async throws -> URLRequest {
        var request = request
        let token = try await getValidAccessToken()
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Загружает профиль пользователя (GET /v1/me).
    func fetchUserProfile() async throws -> SpotifyUserProfile {
        var request = URLRequest(url: profileEndpoint)
        request = try await authorizedRequest(request)

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw SpotifyAuthError.profileRequestFailed(status: -1, message: "Не HTTP-ответ")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "нет тела ответа"
            throw SpotifyAuthError.profileRequestFailed(status: httpResponse.statusCode, message: message)
        }

        let profile = try JSONDecoder().decode(SpotifyUserProfile.self, from: data)
        userProfile = profile
        return profile
    }

    /// Выход: чистит токены, но оставляет Client ID.
    func logout() {
        clearSession()
    }

    // MARK: - Refresh

    private func refreshAccessToken() async throws -> String {
        guard let refreshToken = keychain.string(forKey: KeychainKey.refreshToken) else {
            isAuthenticated = false
            throw SpotifyAuthError.notAuthenticated
        }
        guard let clientID = storedClientID, !clientID.isEmpty else {
            throw SpotifyAuthError.missingClientID
        }

        let tokens = try await requestTokens(parameters: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID
        ])

        persist(tokens: tokens)   // refresh-токен не затирается, если Spotify не вернул новый
        cachedAccessToken = tokens.accessToken
        cachedTokenExpiry = Date().addingTimeInterval(TimeInterval(tokens.expiresIn))
        isAuthenticated = true
        return tokens.accessToken
    }

    // MARK: - Сетевой слой токенов

    private func requestTokens(parameters: [String: String]) async throws -> SpotifyTokenResponse {
        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let body = parameters
            .map { "\($0.key)=\($0.value.urlEncodedFormData())" }
            .joined(separator: "&")
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await urlSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SpotifyAuthError.tokenRequestFailed(status: -1, message: "Не HTTP-ответ")
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let message: String
            if let tokenError = try? JSONDecoder().decode(SpotifyTokenError.self, from: data) {
                message = [tokenError.error, tokenError.errorDescription]
                    .compactMap { $0 }
                    .joined(separator: ": ")
            } else {
                message = String(data: data, encoding: .utf8) ?? "нет тела ответа"
            }
            throw SpotifyAuthError.tokenRequestFailed(status: httpResponse.statusCode, message: message)
        }

        return try JSONDecoder().decode(SpotifyTokenResponse.self, from: data)
    }

    // MARK: - Хранение

    private func persist(tokens: SpotifyTokenResponse) {
        try? keychain.setString(tokens.accessToken, forKey: KeychainKey.accessToken)

        let expiry = Date().addingTimeInterval(TimeInterval(tokens.expiresIn)).timeIntervalSince1970
        try? keychain.setString(String(expiry), forKey: KeychainKey.tokenExpiry)

        if let refreshToken = tokens.refreshToken {
            try? keychain.setString(refreshToken, forKey: KeychainKey.refreshToken)
        }
    }

    private func clearSession() {
        keychain.removeValue(forKey: KeychainKey.accessToken)
        keychain.removeValue(forKey: KeychainKey.refreshToken)
        keychain.removeValue(forKey: KeychainKey.tokenExpiry)
        cachedAccessToken = nil
        cachedTokenExpiry = nil
        userProfile = nil
        isAuthenticated = false
    }

    // MARK: - PKCE-хелперы

    /// 64 случайных байта -> base64url (86 символов; Spotify требует 43-128).
    private static func generateCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            // Практически недостижимый фолбэк на системный ГСЧ
            var generator = SystemRandomNumberGenerator()
            bytes = (0..<64).map { _ in UInt8.random(in: 0...255, using: &generator) }
        }
        return Data(bytes).base64URLEncodedString()
    }

    /// code_challenge = BASE64URL(SHA256(code_verifier)), метод S256.
    private static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64URLEncodedString()
    }

    private static func generateState() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncodedString()
    }
}

// MARK: - ASWebAuthenticationSession: где показывать окно входа

extension SpotifyAuthService: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        return windowScene?.windows.first ?? ASPresentationAnchor()
    }
}

// MARK: - Форма для application/x-www-form-urlencoded

private extension String {
    /// RFC 3986: кодируем всё, кроме unreserved-символов (A-Z a-z 0-9 - . _ ~).
    func urlEncodedFormData() -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}
