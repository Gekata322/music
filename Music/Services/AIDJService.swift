//
//  AIDJService.swift
//  Music
//
//  AI-диджей: подбор треков из медиатеки пользователя по текстовому запросу.
//  Поддерживаются два провайдера:
//    - Google Gemini (generativelanguage.googleapis.com);
//    - любой OpenAI-совместимый REST-эндпоинт (/chat/completions):
//      OpenAI, DeepSeek, OpenRouter, локальный сервер Ollama и т.п.
//
//  Контракт с моделью: на вход — системная инструкция со правилами + список
//  треков медиатеки ("id | артисты | название") + текстовый запрос пользователя;
//  на выходе модель обязана вернуть СТРОГО валидный JSON:
//      {"track_ids": ["<id_1>", "<id_2>"], "comment": "<объяснение подбора>"}
//  Сервис отбрасывает выдуманные ID (не из медиатеки) и возвращает чистый список.
//  API-ключ и параметры провайдера хранятся в Keychain.
//

import Foundation

// MARK: - Провайдеры AI

/// Поддерживаемые AI-провайдеры. Raw value хранится в Keychain.
enum AIProvider: String, CaseIterable, Identifiable {
    /// Google Gemini API (ключ бесплатно выдаётся в Google AI Studio).
    case gemini
    /// Любой OpenAI-совместимый сервер: OpenAI, DeepSeek, OpenRouter, Ollama и т.д.
    case openAICompatible

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gemini: return "Google Gemini"
        case .openAICompatible: return "OpenAI-совместимый"
        }
    }

    /// Базовый URL API по умолчанию (без завершающего слэша).
    var defaultBaseURL: String {
        switch self {
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .openAICompatible: return "https://api.openai.com/v1"
        }
    }

    /// Модель по умолчанию — дешёвая и быстрая, для подбора треков её достаточно.
    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-2.5-flash"
        case .openAICompatible: return "gpt-4o-mini"
        }
    }

    /// Подсказка-плейсхолдер для поля API-ключа в настройках.
    var apiKeyPlaceholder: String {
        switch self {
        case .gemini: return "AIza..."
        case .openAICompatible: return "sk-..."
        }
    }
}

// MARK: - Ошибки AI-сервиса

enum AIServiceError: Error, LocalizedError {
    case notConfigured
    case emptyLibrary
    case emptyResponse
    case badResponseFormat(detail: String)
    case blocked(reason: String)
    case http(status: Int, message: String)
    case noUsableTracks

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "AI не настроен. Выбери провайдера и укажи API-ключ в настройках."
        case .emptyLibrary:
            return "Медиатека пуста — ИИ не из чего выбирать. Сначала сохрани треки в Spotify."
        case .emptyResponse:
            return "AI-сервис вернул пустой ответ. Попробуй ещё раз."
        case .badResponseFormat(let detail):
            return "Не удалось разобрать ответ AI. \(detail)"
        case .blocked(let reason):
            return "Запрос заблокирован фильтрами безопасности AI (\(reason)). Переформулируй запрос."
        case .http(let status, let message):
            return "AI-сервис вернул ошибку \(status): \(message)"
        case .noUsableTracks:
            return "ИИ не выбрал ни одного трека из медиатеки. Попробуй переформулировать запрос."
        }
    }
}

// MARK: - Конфигурация и результат

/// Настройки AI-провайдера. Хранятся в Keychain (API-ключ — секрет).
struct AIConfiguration {
    var provider: AIProvider
    var apiKey: String
    /// Базовый URL API (можно указать прокси или локальный сервер).
    var baseURL: String
    /// Имя модели, например "gemini-2.5-flash" или "gpt-4o-mini".
    var model: String

    init(provider: AIProvider,
         apiKey: String,
         baseURL: String? = nil,
         model: String? = nil) {
        self.provider = provider
        self.apiKey = apiKey
        if let baseURL, !baseURL.isEmpty {
            self.baseURL = baseURL
        } else {
            self.baseURL = provider.defaultBaseURL
        }
        if let model, !model.isEmpty {
            self.model = model
        } else {
            self.model = provider.defaultModel
        }
    }
}

/// Результат подбора: чистый список Spotify ID + объяснение.
struct AISelectionResult {
    /// Spotify ID треков в порядке воспроизведения — только те, что есть в медиатеке.
    let trackIDs: [String]
    /// Короткое объяснение подбора от ИИ (для показа пользователю).
    let comment: String
    /// Сколько предложенных моделью ID не нашлось в медиатеке (для отладки промпта).
    let ignoredSuggestions: Int
    /// Какой провайдер и модель дали подборку.
    let provider: AIProvider
    let model: String
}

// MARK: - Сервис

@MainActor
final class AIDJService {

    // MARK: Ключи Keychain

    private enum KeychainKey {
        static let provider = "ai.provider"
        static let apiKey = "ai.api_key"
        static let baseURL = "ai.base_url"
        static let model = "ai.model"
    }

    /// Сколько треков максимум передаём модели: защита от гигантских медиатек
    /// и лимитов контекста. 600 строк ≈ 12–15 тысяч токенов — влезает во все модели.
    private static let maxLibraryTracksInPrompt = 600

    private let keychain: KeychainStore
    private let urlSession: URLSession

    init(keychain: KeychainStore = .shared, urlSession: URLSession = .shared) {
        self.keychain = keychain
        self.urlSession = urlSession
    }

    // MARK: Настройки

    /// true, если API-ключ уже сохранён.
    var isConfigured: Bool {
        guard let apiKey = keychain.string(forKey: KeychainKey.apiKey) else { return false }
        return !apiKey.isEmpty
    }

    /// Сохраняет конфигурацию AI (вызывается из SettingsView).
    func saveConfiguration(_ configuration: AIConfiguration) {
        let trimmedKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        try? keychain.setString(configuration.provider.rawValue, forKey: KeychainKey.provider)
        try? keychain.setString(trimmedKey, forKey: KeychainKey.apiKey)
        try? keychain.setString(configuration.baseURL, forKey: KeychainKey.baseURL)
        try? keychain.setString(configuration.model, forKey: KeychainKey.model)
    }

    /// Загружает сохранённую конфигурацию; nil, если ключ ещё не сохранён.
    func loadConfiguration() -> AIConfiguration? {
        guard let apiKey = keychain.string(forKey: KeychainKey.apiKey), !apiKey.isEmpty else { return nil }
        let provider = AIProvider(rawValue: keychain.string(forKey: KeychainKey.provider) ?? "") ?? .gemini
        return AIConfiguration(provider: provider,
                               apiKey: apiKey,
                               baseURL: keychain.string(forKey: KeychainKey.baseURL),
                               model: keychain.string(forKey: KeychainKey.model))
    }

    /// Удаляет настройки AI (ключ, провайдера, модель).
    func clearConfiguration() {
        keychain.removeValue(forKey: KeychainKey.provider)
        keychain.removeValue(forKey: KeychainKey.apiKey)
        keychain.removeValue(forKey: KeychainKey.baseURL)
        keychain.removeValue(forKey: KeychainKey.model)
    }

    /// Быстрая проверка, что ключ и модель рабочие (кнопка «Проверить» в настройках).
    /// Бросает ошибку с понятным описанием, если сервис недоступен или ключ неверный.
    func testConfiguration(_ configuration: AIConfiguration) async throws {
        let prompt = "Ответь строго JSON: {\"ok\": true}"
        switch configuration.provider {
        case .gemini:
            _ = try await requestGemini(prompt: prompt, configuration: configuration)
        case .openAICompatible:
            _ = try await requestOpenAICompatible(prompt: prompt, configuration: configuration)
        }
    }

    // MARK: Подбор треков

    /// Просит AI выбрать треки из переданной медиатеки под текстовый запрос.
    /// `library` — треки из SpotifyAPIService (сохранённые, плейлист или топ).
    /// Возвращает только ID, реально присутствующие в `library`.
    func selectTracks(from library: [SpotifyTrack], userRequest: String) async throws -> AISelectionResult {
        guard let configuration = loadConfiguration() else {
            throw AIServiceError.notConfigured
        }

        let tracks = Self.preparedLibrary(from: library)
        guard !tracks.isEmpty else { throw AIServiceError.emptyLibrary }

        let userContent = Self.buildUserContent(
            library: Array(tracks.prefix(Self.maxLibraryTracksInPrompt)),
            userRequest: userRequest
        )

        // Запрос к модели: у Gemini промпт одной строкой,
        // у OpenAI-совместимых — system + user.
        let modelOutput: String
        switch configuration.provider {
        case .gemini:
            modelOutput = try await requestGemini(
                prompt: Self.systemInstruction + "\n\n" + userContent,
                configuration: configuration
            )
        case .openAICompatible:
            modelOutput = try await requestOpenAICompatible(
                prompt: userContent,
                configuration: configuration
            )
        }

        // Разбор строгого JSON: {"track_ids": [...], "comment": "..."}
        let parsed = try Self.parseRecommendation(modelOutput)

        // Фильтрация: модель обязана выбирать из списка, но может ошибиться —
        // выдуманные ID отбрасываем, порядок и уникальность сохраняем.
        let knownIDs = Set(tracks.map { $0.bareSpotifyID })
        var accepted: [String] = []
        var seen = Set<String>()
        var ignored = 0
        for suggestion in parsed.trackIDs {
            guard let id = Self.normalizedSpotifyID(from: suggestion) else { continue }
            guard knownIDs.contains(id) else {
                ignored += 1
                continue
            }
            if seen.insert(id).inserted {
                accepted.append(id)
            }
        }

        guard !accepted.isEmpty else { throw AIServiceError.noUsableTracks }

        return AISelectionResult(trackIDs: accepted,
                                 comment: parsed.comment,
                                 ignoredSuggestions: ignored,
                                 provider: configuration.provider,
                                 model: configuration.model)
    }

    // MARK: Промпт

    /// Системная инструкция: правила выбора и формат ответа. Одинакова для всех провайдеров.
    private static let systemInstruction = """
    Ты — персональный ИИ-диджей в музыкальном приложении.
    Тебе дают медиатеку пользователя (список треков, которые у него реально есть) и его текстовый запрос.

    ПРАВИЛА:
    1. Выбирай треки ТОЛЬКО из переданного списка. Не выдумывай ID и не предлагай треки вне списка.
    2. Учитывай запрос: настроение, жанр, ситуацию, время суток; подбирай похожих артистов внутри медиатеки.
    3. Порядок треков в ответе = порядок воспроизведения. Начни с трека, который сразу задаёт настроение.
    4. Обычно выбирай 10–30 треков, если пользователь не попросил другое количество.
    5. Ответь СТРОГО одним валидным JSON-объектом, без markdown-обёртки и без какого-либо текста вокруг, в формате:
    {"track_ids": ["<id_1>", "<id_2>"], "comment": "<короткое объяснение подбора на русском, 1-2 предложения>"}
    """

    /// Список медиатеки + запрос пользователя (роль user для OpenAI, часть промпта для Gemini).
    private static func buildUserContent(library: [SpotifyTrack], userRequest: String) -> String {
        let request = userRequest.trimmingCharacters(in: .whitespacesAndNewlines)

        var lines: [String] = []
        lines.append("МЕДИАТЕКА (формат: id | артисты | название):")
        for track in library {
            let artists = track.artistNames.isEmpty ? "неизвестный исполнитель" : track.artistNames
            lines.append("\(track.bareSpotifyID) | \(artists) | \(track.name)")
        }
        lines.append("")
        lines.append("ЗАПРОС ПОЛЬЗОВАТЕЛЯ: \(request.isEmpty ? "Составь приятную подборку на твой вкус." : request)")
        return lines.joined(separator: "\n")
    }

    // MARK: Google Gemini

    /// POST {base}/models/{model}:generateContent?key=...  ->  candidates[0].content.parts[*].text
    private func requestGemini(prompt: String, configuration: AIConfiguration) async throws -> String {
        let base = Self.normalizedBaseURL(configuration.baseURL)
        let endpoint = "\(base)/models/\(configuration.model):generateContent"
        guard var components = URLComponents(string: endpoint) else {
            throw AIServiceError.badResponseFormat(detail: "Некорректный base URL: «\(configuration.baseURL)»")
        }
        components.queryItems = [URLQueryItem(name: "key", value: configuration.apiKey)]
        guard let url = components.url else {
            throw AIServiceError.badResponseFormat(detail: "Некорректный base URL: «\(configuration.baseURL)»")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90   // подбор по большой медиатеке может думать дольше обычного запроса
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "contents": [
                ["parts": [["text": prompt]]]
            ],
            "generationConfig": [
                // Жёсткий JSON на уровне API — markdown-обёртка не появится в принципе.
                "responseMimeType": "application/json",
                "temperature": 0.9,
                "maxOutputTokens": 2048
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await perform(request: request)
        return try Self.extractGeminiText(from: data)
    }

    private static func extractGeminiText(from data: Data) throws -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AIServiceError.badResponseFormat(detail: "Ответ не является JSON.")
        }
        if let feedback = json["promptFeedback"] as? [String: Any],
           let blockReason = feedback["blockReason"] as? String {
            throw AIServiceError.blocked(reason: blockReason)
        }
        guard let candidates = json["candidates"] as? [[String: Any]],
              let firstCandidate = candidates.first else {
            throw AIServiceError.badResponseFormat(detail: "В ответе нет поля candidates.")
        }
        if let finishReason = firstCandidate["finishReason"] as? String,
           finishReason.uppercased() == "SAFETY" {
            throw AIServiceError.blocked(reason: "SAFETY")
        }
        guard let content = firstCandidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw AIServiceError.badResponseFormat(detail: "В ответе нет текста модели.")
        }
        let text = parts.compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw AIServiceError.emptyResponse }
        return text
    }

    // MARK: OpenAI-совместимый REST

    /// POST {base}/chat/completions (Authorization: Bearer <ключ>) -> choices[0].message.content
    private func requestOpenAICompatible(prompt: String, configuration: AIConfiguration) async throws -> String {
        let base = Self.normalizedBaseURL(configuration.baseURL)
        guard let url = URL(string: "\(base)/chat/completions") else {
            throw AIServiceError.badResponseFormat(detail: "Некорректный base URL: «\(configuration.baseURL)»")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")

        // Некоторые OpenAI-совместимые серверы не знают response_format или temperature:
        // при 400 с упоминанием поля пробуем ещё раз без него (максимум 2 среза полей).
        var omitResponseFormat = false
        var omitTemperature = false

        while true {
            var body: [String: Any] = [
                "model": configuration.model,
                "messages": [
                    ["role": "system", "content": Self.systemInstruction],
                    ["role": "user", "content": prompt]
                ]
            ]
            if !omitResponseFormat {
                // Просим JSON-режим; требование дублируется в промпте, так что и без него сработает.
                body["response_format"] = ["type": "json_object"]
            }
            if !omitTemperature {
                body["temperature"] = 0.9
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            do {
                let data = try await perform(request: request)
                return try Self.extractOpenAIText(from: data)
            } catch let error as AIServiceError {
                guard case .http(let status, let message) = error, status == 400 else { throw error }
                let lowercasedMessage = message.lowercased()
                if !omitResponseFormat, lowercasedMessage.contains("response_format") {
                    omitResponseFormat = true
                    continue
                }
                if !omitTemperature, lowercasedMessage.contains("temperature") {
                    omitTemperature = true
                    continue
                }
                throw error
            }
        }
    }

    private static func extractOpenAIText(from data: Data) throws -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AIServiceError.badResponseFormat(detail: "Ответ не является JSON.")
        }
        guard let choices = json["choices"] as? [[String: Any]],
              let firstChoice = choices.first else {
            throw AIServiceError.badResponseFormat(detail: "В ответе нет поля choices.")
        }
        guard let message = firstChoice["message"] as? [String: Any] else {
            throw AIServiceError.badResponseFormat(detail: "В ответе нет message.")
        }
        let text = (message["content"] as? String) ?? ""
        guard !text.isEmpty else { throw AIServiceError.emptyResponse }
        return text
    }

    // MARK: Сеть

    private func perform(request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            let (fetchedData, fetchedResponse) = try await urlSession.data(for: request)
            data = fetchedData
            response = fetchedResponse
        } catch {
            throw AIServiceError.http(status: -1, message: "Сеть недоступна: \(error.localizedDescription)")
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AIServiceError.badResponseFormat(detail: "Ответ не является HTTP.")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let message = Self.extractAPIErrorMessage(from: data) ?? "HTTP \(httpResponse.statusCode)"
            throw AIServiceError.http(status: httpResponse.statusCode, message: message)
        }
        guard !data.isEmpty else { throw AIServiceError.emptyResponse }
        return data
    }

    /// Достаёт понятное сообщение об ошибке из тела ответа
    /// (формат OpenAI и Gemini: {"error": {"message": ...}}).
    private static func extractAPIErrorMessage(from data: Data) -> String? {
        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let error = json["error"] as? [String: Any],
               let message = error["message"] as? String, !message.isEmpty {
                return message
            }
            if let message = json["message"] as? String, !message.isEmpty {
                return message
            }
        }
        let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        return String(raw.prefix(300))
    }

    // MARK: Разбор ответа модели

    private static func parseRecommendation(_ output: String) throws -> (trackIDs: [String], comment: String) {
        guard let jsonString = extractJSONObject(from: output),
              let jsonData = jsonString.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            let snippet = String(output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            throw AIServiceError.badResponseFormat(detail: "Фрагмент ответа: «\(snippet)»")
        }

        // Основной ключ — track_ids; на случай, если модель чуть отклонится от
        // формата, принимаем частые варианты написания.
        let rawSuggestions = json["track_ids"] ?? json["trackIds"] ?? json["tracks"] ?? json["ids"]
        var ids: [String] = []
        if let strings = rawSuggestions as? [String] {
            ids = strings
        } else if let objects = rawSuggestions as? [[String: Any]] {
            // {"tracks": [{"id": "...", "name": "..."}]}
            ids = objects.compactMap { $0["id"] as? String }
        } else if let mixed = rawSuggestions as? [Any] {
            ids = mixed.compactMap {
                ($0 as? String) ?? (($0 as? [String: Any])?["id"] as? String)
            }
        }

        let comment = ((json["comment"] as? String)
            ?? (json["explanation"] as? String)
            ?? (json["reason"] as? String)) ?? ""

        guard !ids.isEmpty else { throw AIServiceError.noUsableTracks }
        return (ids, comment.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Снимает markdown-обёртку ```json ... ``` и обрезает всё вокруг фигурных скобок.
    private static func extractJSONObject(from text: String) -> String? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasPrefix("```") {
            // Убираем первую строку ("```json") и закрывающий забор ("```").
            if let firstNewline = trimmed.firstIndex(of: "\n") {
                trimmed = String(trimmed[trimmed.index(after: firstNewline)...])
            }
            if let closingFence = trimmed.range(of: "```", options: .backwards) {
                trimmed = String(trimmed[..<closingFence.lowerBound])
            }
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let openingBrace = trimmed.firstIndex(of: "{"),
              let closingBrace = trimmed.lastIndex(of: "}"),
              openingBrace < closingBrace else { return nil }
        return String(trimmed[openingBrace...closingBrace])
    }

    /// Приводит ответ модели к голому Spotify ID (принимает и "spotify:track:...", и ссылку).
    private static func normalizedSpotifyID(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if trimmed.hasPrefix("spotify:track:") {
            let id = String(trimmed.dropFirst("spotify:track:".count))
            return id.isEmpty ? nil : id
        }
        if let range = trimmed.range(of: "open.spotify.com/track/") {
            // Spotify ID — 22 символа base62 после /track/.
            let id = trimmed[range.upperBound...].prefix(22)
            return id.isEmpty ? nil : String(id)
        }
        return trimmed
    }

    // MARK: Вспомогательные

    /// Готовит медиатеку: только реальные треки каталога (у локальных файлов Spotify
    /// id == nil — ИИ такие выбрать не должен), без дубликатов.
    private static func preparedLibrary(from library: [SpotifyTrack]) -> [SpotifyTrack] {
        var seen = Set<String>()
        var unique: [SpotifyTrack] = []
        for track in library {
            guard let id = track.id else { continue }   // локальные файлы пропускаем
            if seen.insert(id).inserted {
                unique.append(track)
            }
        }
        return unique
    }

    private static func normalizedBaseURL(_ raw: String) -> String {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") {
            base.removeLast()
        }
        return base
    }
}
