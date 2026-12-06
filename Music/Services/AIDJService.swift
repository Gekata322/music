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

import Foundation

// MARK: - Провайдеры AI

enum AIProvider: String, CaseIterable, Identifiable {
    case gemini
    case openAICompatible

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gemini: return "Google Gemini"
        case .openAICompatible: return "OpenAI-совместимый"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .openAICompatible: return "https://models.github.ai/inference"
        }
    }

    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-3.5-flash-lite"
        case .openAICompatible: return "openai/gpt-4o-mini"
        }
    }

    var apiKeyPlaceholder: String {
        switch self {
        case .gemini: return "AIza..."
        case .openAICompatible: return "ghp_... или sk-..."
        }
    }
}

// MARK: - Ошибки AI-сервиса

enum AIServiceError: Error, LocalizedError {
    case notConfigured
    case emptyLibrary
    case emptyResponse
    case truncatedResponse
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
        case .truncatedResponse:
            return "AI уложился в лимит токенов и не вернул ответ целиком. Запроси меньше треков и попробуй ещё раз."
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

struct AIConfiguration {
    var provider: AIProvider
    var apiKey: String
    var baseURL: String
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

struct AISelectionResult {
    let trackIDs: [String]
    let comment: String
    let ignoredSuggestions: Int
    let provider: AIProvider
    let model: String
}

struct AITrackSuggestion: Equatable {
    let artist: String
    let title: String
}

struct AIGeneratedTracks {
    let tracks: [AITrackSuggestion]
    let comment: String
    let provider: AIProvider
    let model: String
}

// MARK: - Сервис

@MainActor
final class AIDJService {

    private enum KeychainKey {
        static let provider = "ai.provider"
        static let apiKey = "ai.api_key"
        static let baseURL = "ai.base_url"
        static let model = "ai.model"
    }

    private static let maxLibraryTracksInPrompt = 600

    private let keychain: KeychainStore
    private let urlSession: URLSession

    init(keychain: KeychainStore = .shared, urlSession: URLSession = .shared) {
        self.keychain = keychain
        self.urlSession = urlSession
    }

    // MARK: Настройки

    var isConfigured: Bool {
        guard let apiKey = keychain.string(forKey: KeychainKey.apiKey) else { return false }
        return !apiKey.isEmpty
    }

    func saveConfiguration(_ configuration: AIConfiguration) {
        let trimmedKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        try? keychain.setString(configuration.provider.rawValue, forKey: KeychainKey.provider)
        try? keychain.setString(trimmedKey, forKey: KeychainKey.apiKey)
        try? keychain.setString(configuration.baseURL, forKey: KeychainKey.baseURL)
        try? keychain.setString(configuration.model, forKey: KeychainKey.model)
    }

    func loadConfiguration() -> AIConfiguration? {
        guard let apiKey = keychain.string(forKey: KeychainKey.apiKey), !apiKey.isEmpty else { return nil }
        let provider = AIProvider(rawValue: keychain.string(forKey: KeychainKey.provider) ?? "") ?? .gemini
        return AIConfiguration(provider: provider,
                               apiKey: apiKey,
                               baseURL: keychain.string(forKey: KeychainKey.baseURL),
                               model: keychain.string(forKey: KeychainKey.model))
    }

    func clearConfiguration() {
        keychain.removeValue(forKey: KeychainKey.provider)
        keychain.removeValue(forKey: KeychainKey.apiKey)
        keychain.removeValue(forKey: KeychainKey.baseURL)
        keychain.removeValue(forKey: KeychainKey.model)
    }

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

    func selectTracksFromLibrary(_ tracks: [Track], userRequest: String, limit: Int = 30) async throws -> AISelectionResult {
        guard let configuration = loadConfiguration() else {
            throw AIServiceError.notConfigured
        }

        let catalog = Self.deduplicated(tracks)
        guard !catalog.isEmpty else { throw AIServiceError.emptyLibrary }

        let capped = Array(catalog.prefix(Self.maxLibraryTracksInPrompt))
        let instruction = Self.libraryInstruction(limit: limit)
        let userContent = Self.buildLibraryContent(library: capped, userRequest: userRequest)

        // Замыкание parse имеет тип (String) throws -> T: вызов бросающей
        // функции внутри обязан быть помечен try, иначе сборка не проходит.
        let parsed = try await requestJSON(configuration: configuration,
                                           instruction: instruction,
                                           userContent: userContent) {
            try Self.parseTrackIDs($0)
        }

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

    func generatePlaylist(userRequest: String, trackCount: Int) async throws -> AIGeneratedTracks {
        guard let configuration = loadConfiguration() else {
            throw AIServiceError.notConfigured
        }

        let count = max(3, min(trackCount, 30))
        let trimmed = userRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        let userContent = "ЗАПРОС ПОЛЬЗОВАТЕЛЯ: \(trimmed.isEmpty ? "Собери бодрый плейлист на каждый день." : trimmed)"
        let instruction = Self.generationInstruction(count: count)

        // Аналогично: замыкание throwing — внутри обязателен try.
        let parsed = try await requestJSON(configuration: configuration,
                                           instruction: instruction,
                                           userContent: userContent) {
            try Self.parseGeneratedTracks($0)
        }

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

    // MARK: Запрос с автоповтором

    /// Один запрос к модели + автоматическая вторая попытка, если ответ
    /// не удалось разобрать как JSON: со второй попытки в промпт добавляется
    /// требование вернуть ровно JSON без текста вокруг.
    private func requestJSON<T>(configuration: AIConfiguration,
                                instruction: String,
                                userContent: String,
                                parse: (String) throws -> T) async throws -> T {
        var clarifier = ""
        for attempt in 0...1 {
            let output: String
            switch configuration.provider {
            case .gemini:
                output = try await requestGemini(prompt: instruction + clarifier + "\n\n" + userContent,
                                                 configuration: configuration)
            case .openAICompatible:
                output = try await requestOpenAICompatible(prompt: userContent,
                                                           systemInstruction: instruction + clarifier,
                                                           configuration: configuration)
            }
            do {
                return try parse(output)
            } catch let error as AIServiceError {
                guard case .badResponseFormat = error, attempt == 0 else { throw error }
                clarifier = "\n\nВАЖНО: прошлый ответ не удалось разобрать. Ответь ровно одним валидным JSON-объектом — без markdown, без ``` и без любого текста вокруг."
            }
        }
        throw AIServiceError.emptyResponse
    }

    // MARK: Google Gemini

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

        // Думающие модели Gemini тратят выходные токены на рассуждения:
        // даём большой лимит и пробуем отключить thinking — иначе при
        // малом лимите ответ приходит пустым (finishReason MAX_TOKENS).
        // Если модель не знает thinkingConfig, на 400 убираем его и повторяем.
        var omitThinkingConfig = false
        while true {
            var generationConfig: [String: Any] = [
                "responseMimeType": "application/json",
                "temperature": 0.9,
                "maxOutputTokens": 16384
            ]
            if !omitThinkingConfig {
                generationConfig["thinkingConfig"] = ["thinkingBudget": 0]
            }

            let body: [String: Any] = [
                "contents": [
                    ["parts": [["text": prompt]]]
                ],
                "generationConfig": generationConfig
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            do {
                let data = try await perform(request: request)
                return try Self.extractGeminiText(from: data)
            } catch let error as AIServiceError {
                guard case .http(let status, let message) = error, status == 400 else { throw error }
                if !omitThinkingConfig, message.lowercased().contains("thinking") {
                    omitThinkingConfig = true
                    continue
                }
                throw error
            }
        }
    }

    private static func extractGeminiText(from data: Data) throws -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let raw = String(data: data, encoding: .utf8)?.prefix(150) ?? ""
            throw AIServiceError.badResponseFormat(detail: "Ответ не является JSON: \(raw)")
        }
        if let feedback = json["promptFeedback"] as? [String: Any],
           let blockReason = feedback["blockReason"] as? String {
            throw AIServiceError.blocked(reason: blockReason)
        }
        guard let candidates = json["candidates"] as? [[String: Any]],
              let firstCandidate = candidates.first else {
            throw AIServiceError.badResponseFormat(detail: "В ответе нет поля candidates.")
        }

        let finishReason = (firstCandidate["finishReason"] as? String)?.uppercased()
        if finishReason == "SAFETY" {
            throw AIServiceError.blocked(reason: "SAFETY")
        }

        guard let content = firstCandidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            if finishReason == "MAX_TOKENS" {
                throw AIServiceError.truncatedResponse
            }
            throw AIServiceError.badResponseFormat(detail: "В ответе нет текста модели.")
        }

        let text = parts.compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else {
            if finishReason == "MAX_TOKENS" {
                throw AIServiceError.truncatedResponse
            }
            throw AIServiceError.emptyResponse
        }
        return text
    }

    // MARK: OpenAI-совместимый REST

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
            let raw = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AIServiceError.badResponseFormat(detail: "Сервер вернул не JSON: \(String(raw.prefix(150)))")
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
                ($0 as? String) ?? (($0 as? [String: Any])?["id"] as? String)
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

    /// Снимает markdown-обёртку ```json ... ``` (даже если их несколько), вырезает
    /// размышления «думающих» моделей (<think>…</think>) и берёт JSON от первой { до последней }.
    private static func extractJSONObject(from text: String) -> String? {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let thinkEnd = cleaned.range(of: "</think>") {
            cleaned = String(cleaned[thinkEnd.upperBound...])
        }
        cleaned = cleaned
            .replacingOccurrences(of: "```json", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let openingBrace = cleaned.firstIndex(of: "{"),
              let closingBrace = cleaned.lastIndex(of: "}"),
              openingBrace < closingBrace else { return nil }
        return String(cleaned[openingBrace...closingBrace])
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
