//
//  AIDJService.swift
//  Music
//
//  ИИ-диджей с двумя режимами:
//    1. «Из медиатеки» — выбирает треки из локальной медиатеки пользователя
//       (избранное + история) под текстовый запрос.
//    2. «Сгенерировать» — придумывает плейлист по запросу: возвращает список
//       «Исполнитель — Название трека», приложение само находит каждый трек
//       поиском YouTube и сразу запускает очередь.
//
//  Поддерживаются два провайдера:
//    - Google Gemini (generativelanguage.googleapis.com);
//    - любой OpenAI-совместимый REST-эндпоинт (/chat/completions):
//      OpenAI, DeepSeek, OpenRouter, локальный Ollama и т.п.
//
//  Контракт с моделью: на выходе СТРОГО валидный JSON:
//      режим 1: {"track_ids": [...], "comment": "..."}   (id — только из списка)
//      режим 2: {"tracks": [{"artist": "...", "title": "..."}], "comment": "..."}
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

    /// Модель по умолчанию — дешёвая и быстрая.
    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-2.5-flash"
        case .openAICompatible: return "gpt-4o-mini"
        }
    }

    /// Подсказка-плейсхолдер для поля API-ключа.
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
            return "AI не настроен. Укажи провайдера и API-ключ в Настройках."
        case .emptyLibrary:
            return "Медиатека пуста — ИИ не из чего выбирать. Добавь треки в избранное (звёздочка в поиске) или послушай что-нибудь."
        case .emptyResponse:
            return "AI-сервис вернул пустой ответ. Попробуй ещё раз."
        case .badResponseFormat(let detail):
            return "Не удалось разобрать ответ AI. \(detail)"
        case .blocked(let reason):
            return "Запрос заблокирован фильтрами безопасности AI (\(reason)). Переформулируй запрос."
        case .http(let status, let message):
            return "AI-сервис вернул ошибку \(status): \(message)"
        case .noUsableTracks:
            return "ИИ не предложил ни одного рабочего трека. Попробуй переформулировать запрос."
        }
    }
}

// MARK: - Конфигурация и результаты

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

/// Результат подбора из медиатеки: список id (videoId) + объяснение.
struct AISelectionResult {
    let trackIDs: [String]
    let comment: String
    let ignoredSuggestions: Int
    let provider: AIProvider
    let model: String
}

/// Один трек из сгенерированного плейлиста.
struct AITrackSuggestion: Equatable {
    let artist: String
    let title: String
}

/// Сгенерированный плейлист целиком.
struct AIGeneratedTracks {
    let tracks: [AITrackSuggestion]
    let comment: String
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
    /// и лимитов контекста.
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

    /// Сохраняет конфигурацию AI (вызывается из настроек и онбординга).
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

    /// Быстрая проверка, что ключ и модель рабочие (кнопка «Проверить»).
    func testConfiguration(_ configuration: AIConfiguration) async throws {
        let instruction = "Ты отвечаешь строго валидным JSON."
        let prompt = "Ответь строго JSON: {\"ok\": true}"
        switch configuration.provider {
        case .gemini:
            _ = try await requestGemini(prompt: instruction + "\n\n" + prompt, configuration: configuration)
        case .openAICompatible:
            _ = try await requestOpenAICompatible(prompt: prompt, systemInstruction: instruction, configuration: configuration)
        }
    }

    // MARK: Режим 1 — подбор из медиатеки

    /// Просит AI выбрать треки из переданной медиатеки под текстовый запрос.
    /// Возвращает только videoId, реально присутствующие в списке, в порядке ИИ.
    func selectTracksFromLibrary(_ tracks: [Track], userRequest: String, limit: Int = 30) async throws -> AISelectionResult {
        guard let configuration = loadConfiguration() else {
            throw AIServiceError.notConfigured
        }

        let catalog = Self.deduplicated(tracks)
        guard !catalog.isEmpty else { throw AIServiceError.emptyLibrary }

        let capped = Array(catalog.prefix(Self.maxLibraryTracksInPrompt))
        let instruction = Self.libraryInstruction(limit: limit)
        let userContent = Self.buildLibraryContent(library: capped, userRequest: userRequest)

        let modelOutput: String
        switch configuration.provider {
        case .gemini:
            modelOutput = try await requestGemini(prompt: instruction + "\n\n" + userContent, configuration: configuration)
        case .openAICompatible:
            modelOutput = try await requestOpenAICompatible(prompt: userContent, systemInstruction: instruction, configuration: configuration)
        }

        let parsed = try Self.parseTrackIDs(modelOutput)

        // Фильтрация: выдуманные id отбрасываем, порядок и уникальность сохраняем.
        let knownIDs = Set(capped.map(\.videoId))
        var accepted: [String] = []
        var seen = Set<String>()
        var ignored = 0
        for suggestion in parsed.ids {
            let id = suggestion.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private static func libraryInstruction(limit: Int) -> String {
        """
        Ты — персональный ИИ-диджей в музыкальном приложении.
        Тебе дают медиатеку пользователя (треки, которые у него реально сохранены) и его текстовый запрос.

        ПРАВИЛА:
        1. Выбирай треки ТОЛЬКО из переданного списка. Не выдумывай id.
        2. Учитывай запрос: настроение, жанр, ситуацию; порядок треков = порядок воспроизведения.
        3. Выбери до \(limit) треков (можно меньше, если список короткий).
        4. Ответь СТРОГО одним валидным JSON-объектом, без markdown-обёртки и без текста вокруг, в формате:
        {"track_ids": ["<id_1>", "<id_2>"], "comment": "<короткое объяснение подбора на русском, 1-2 предложения>"}
        """
    }

    private static func buildLibraryContent(library: [Track], userRequest: String) -> String {
        let request = userRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = []
        lines.append("МЕДИАТЕКА (формат: id | исполнитель | название):")
        for track in library {
            let artist = track.artist.isEmpty ? "неизвестный исполнитель" : track.artist
            lines.append("\(track.videoId) | \(artist) | \(track.title)")
        }
        lines.append("")
        lines.append("ЗАПРОС ПОЛЬЗОВАТЕЛЯ: \(request.isEmpty ? "Собери приятный микс на твой вкус." : request)")
        return lines.joined(separator: "\n")
    }

    // MARK: Режим 2 — генерация нового плейлиста

    /// Просит AI придумать плейлист «Исполнитель — Название» по запросу.
    /// Приложение потом само находит треки поиском YouTube.
    func generatePlaylist(userRequest: String, trackCount: Int) async throws -> AIGeneratedTracks {
        guard let configuration = loadConfiguration() else {
            throw AIServiceError.notConfigured
        }

        let count = max(3, min(trackCount, 30))
        let trimmed = userRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        let userContent = "ЗАПРОС ПОЛЬЗОВАТЕЛЯ: \(trimmed.isEmpty ? "Собери бодрый плейлист на каждый день." : trimmed)"
        let instruction = Self.generationInstruction(count: count)

        let modelOutput: String
        switch configuration.provider {
        case .gemini:
            modelOutput = try await requestGemini(prompt: instruction + "\n\n" + userContent, configuration: configuration)
        case .openAICompatible:
            modelOutput = try await requestOpenAICompatible(prompt: userContent, systemInstruction: instruction, configuration: configuration)
        }

        let parsed = try Self.parseGeneratedTracks(modelOutput)
        guard !parsed.tracks.isEmpty else { throw AIServiceError.noUsableTracks }

        return AIGeneratedTracks(tracks: parsed.tracks,
                                 comment: parsed.comment,
                                 provider: configuration.provider,
                                 model: configuration.model)
    }

    private static func generationInstruction(count: Int) -> String {
        """
        Ты — персональный ИИ-диджей. Составь плейлист из \(count) реальных существующих песен под запрос пользователя.

        ПРАВИЛА:
        1. Только реальные песни: точные названия и исполнители, ничего выдуманного.
        2. Треки должны сочетаться по жанру и настроению и плавно перетекать друг в друга.
        3. Разнообразь: не больше двух песен одного исполнителя.
        4. Ответь СТРОГО одним валидным JSON-объектом, без markdown-обёртки и без текста вокруг, в формате:
        {"tracks": [{"artist": "Исполнитель", "title": "Название трека"}], "comment": "<короткое пояснение подбора на русском>"}
        """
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
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "contents": [
                ["parts": [["text": prompt]]]
            ],
            "generationConfig": [
                // Жёсткий JSON на уровне API — markdown-обёртка не появится в принципе.
                "responseMimeType": "application/json",
                "temperature": 0.9,
                "maxOutputTokens": 4096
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
    private func requestOpenAICompatible(prompt: String, systemInstruction: String, configuration: AIConfiguration) async throws -> String {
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
        // при 400 с упоминанием поля пробуем ещё раз без него.
        var omitResponseFormat = false
        var omitTemperature = false

        while true {
            var body: [String: Any] = [
                "model": configuration.model,
                "messages": [
                    ["role": "system", "content": systemInstruction],
                    ["role": "user", "content": prompt]
                ]
            ]
            if !omitResponseFormat {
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

    /// Достаёт понятное сообщение об ошибке из тела ответа.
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

    // MARK: Разбор ответов модели

    private static func parseTrackIDs(_ output: String) throws -> (ids: [String], comment: String) {
        guard let jsonString = extractJSONObject(from: output),
              let jsonData = jsonString.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            let snippet = String(output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            throw AIServiceError.badResponseFormat(detail: "Фрагмент ответа: «\(snippet)»")
        }

        let rawSuggestions = json["track_ids"] ?? json["trackIds"] ?? json["tracks"] ?? json["ids"]
        var ids: [String] = []
        if let strings = rawSuggestions as? [String] {
            ids = strings
        } else if let objects = rawSuggestions as? [[String: Any]] {
            ids = objects.compactMap { $0["id"] as? String }
        } else if let mixed = rawSuggestions as? [Any] {
            ids = mixed.compactMap {
                ($0 as? String) ?? (($0 as? [String: Any])? ["id"] as? String)
            }
        }

        let comment = ((json["comment"] as? String)
            ?? (json["explanation"] as? String)
            ?? (json["reason"] as? String)) ?? ""

        guard !ids.isEmpty else { throw AIServiceError.noUsableTracks }
        return (ids, comment.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseGeneratedTracks(_ output: String) throws -> (tracks: [AITrackSuggestion], comment: String) {
        guard let jsonString = extractJSONObject(from: output),
              let jsonData = jsonString.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            let snippet = String(output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            throw AIServiceError.badResponseFormat(detail: "Фрагмент ответа: «\(snippet)»")
        }

        var suggestions: [AITrackSuggestion] = []
        let rawTracks = json["tracks"] ?? json["songs"] ?? json["items"]

        if let objects = rawTracks as? [[String: Any]] {
            for object in objects {
                let title = ((object["title"] as? String)
                    ?? (object["name"] as? String)
                    ?? (object["track"] as? String)) ?? ""
                let artist = ((object["artist"] as? String)
                    ?? (object["author"] as? String)
                    ?? (object["performer"] as? String)) ?? ""
                let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanTitle.isEmpty else { continue }
                suggestions.append(AITrackSuggestion(artist: cleanArtist.removingTopicSuffix(), title: cleanTitle))
            }
        } else if let lines = rawTracks as? [String] {
            // Запасной формат: ["Исполнитель — Название", ...]
            for line in lines {
                for separator in [" - ", " – ", " — "] {
                    if let range = line.range(of: separator) {
                        let artist = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                        let title = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                        if !title.isEmpty {
                            suggestions.append(AITrackSuggestion(artist: artist.removingTopicSuffix(), title: title))
                        }
                        break
                    }
                }
            }
        }

        let comment = ((json["comment"] as? String)
            ?? (json["explanation"] as? String)
            ?? (json["reason"] as? String)) ?? ""

        return (suggestions, comment.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Снимает markdown-обёртку ```json ... ``` и обрезает всё вокруг фигурных скобок.
    private static func extractJSONObject(from text: String) -> String? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasPrefix("```") {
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

    // MARK: Вспомогательные

    private static func deduplicated(_ tracks: [Track]) -> [Track] {
        var seen = Set<String>()
        return tracks.filter { seen.insert($0.videoId).inserted }
    }

    private static func normalizedBaseURL(_ raw: String) -> String {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") {
            base.removeLast()
        }
        return base
    }
}
