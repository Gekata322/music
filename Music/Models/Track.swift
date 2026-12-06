//
//  Track.swift
//  Music
//
//  Универсальная модель трека YouTube / YouTube Music.
//  Единый тип для результатов поиска, медиатеки, очередей и плейлистов.
//

import Foundation

struct Track: Codable, Identifiable, Hashable {
    /// Идентификатор видео на YouTube — он же id трека.
    let videoId: String
    var title: String
    var artist: String
    /// Ссылка на превью (i.ytimg.com или прокси зеркала).
    var thumbnailURL: String?
    /// Длительность в секундах, если известна из поиска.
    var duration: TimeInterval?

    var id: String { videoId }

    init(videoId: String,
         title: String,
         artist: String,
         thumbnailURL: String? = nil,
         duration: TimeInterval? = nil) {
        self.videoId = videoId
        self.title = title
        self.artist = artist
        self.thumbnailURL = thumbnailURL
        self.duration = duration
    }

    static func == (lhs: Track, rhs: Track) -> Bool { lhs.videoId == rhs.videoId }

    func hash(into hasher: inout Hasher) { hasher.combine(videoId) }

    /// Строка для повторного поиска трека «исполнитель + название».
    var searchQuery: String {
        let cleanArtist = artist.removingTopicSuffix()
        if cleanArtist.isEmpty { return title }
        return "\(cleanArtist) \(title)"
    }

    // MARK: Обложки

    /// Обложка в максимальном разрешении: YouTube maxresdefault (1280×720)
    /// или SoundCloud t500x500. Нужна для полноэкранного плеера и экрана
    /// блокировки, где сжатое превью заметно «мылится».
    var highResThumbnailURL: URL? {
        guard let urlString = thumbnailURL, !urlString.isEmpty else { return nil }
        return Self.highResThumbnailURL(fromString: urlString)
    }

    /// Строит ссылку на максимальное разрешение из любого варианта превью:
    /// i.ytimg.com/vi/…, /vi_webp/…, прокси Piped/Invidious, SoundCloud.
    /// Из пути достаём id видео и строим канонический URL на CDN YouTube.
    /// Разобрать не удалось — возвращаем исходную ссылку.
    static func highResThumbnailURL(fromString urlString: String) -> URL? {
        if urlString.contains("sndcdn.com") {
            let upgraded = urlString.replacingOccurrences(of: "-large.jpg", with: "-t500x500.jpg")
            return URL(string: upgraded) ?? URL(string: urlString)
        }
        guard let url = URL(string: urlString) else { return nil }
        let components = url.pathComponents
        if let viIndex = components.firstIndex(where: { $0 == "vi" || $0 == "vi_webp" }),
           viIndex + 1 < components.count {
            let videoId = components[viIndex + 1]
            let isYouTubeId = videoId.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil
            if isYouTubeId {
                return URL(string: "https://i.ytimg.com/vi/\(videoId)/maxresdefault.jpg")
            }
        }
        return url
    }

    /// Обложка для списков: YouTube mqdefault (320×180) или SoundCloud
    /// t200x200. В разы меньше по весу, чем maxresdefault, — поиск,
    /// медиатека и мини-плеер грузятся и скроллятся заметно быстрее,
    /// а 320px на строку списка на глаз не отличить от 1280px.
    var smallThumbnailURL: URL? {
        guard let urlString = thumbnailURL, !urlString.isEmpty else { return nil }
        return Self.smallThumbnailURL(fromString: urlString)
    }

    /// Строит ссылку на компактное превью из любого варианта: i.ytimg.com/vi/…,
    /// /vi_webp/…, прокси Piped/Invidious, SoundCloud. Из пути достаём id
    /// видео и подставляем маленький вариант на CDN. Разобрать не удалось —
    /// возвращаем исходную ссылку.
    static func smallThumbnailURL(fromString urlString: String) -> URL? {
        if urlString.contains("sndcdn.com") {
            let upgraded = urlString.replacingOccurrences(of: "-large.jpg", with: "-t200x200.jpg")
            return URL(string: upgraded) ?? URL(string: urlString)
        }
        guard let url = URL(string: urlString) else { return nil }
        let components = url.pathComponents
        if let viIndex = components.firstIndex(where: { $0 == "vi" || $0 == "vi_webp" }),
           viIndex + 1 < components.count {
            let videoId = components[viIndex + 1]
            let isYouTubeId = videoId.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil
            if isYouTubeId {
                return URL(string: "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg")
            }
        }
        return url
    }
}

// MARK: - Вспомогательные расширения

extension String {
    /// Убирает суффикс «- Topic», который YouTube добавляет к каналам артистов.
    func removingTopicSuffix() -> String {
        var result = self
        for suffix in [" - Topic", " – Topic", " — Topic", "- Topic"] {
            if result.hasSuffix(suffix) {
                result = String(result.dropLast(suffix.count))
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Раскодирует HTML-мнемоники, которые отдают API YouTube.
    func decodingHTMLEntities() -> String {
        var result = self
        let entities = [
            "&amp;": "&",
            "&lt;": "<",
            "&gt;": ">",
            "&quot;": "\"",
            "&#39;": "'",
            "&#x27;": "'",
            "&apos;": "'",
            "&nbsp;": " "
        ]
        for (entity, replacement) in entities {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }
}

extension TimeInterval {
    /// «3:05» или «1:02:33».
    var clockString: String {
        guard isFinite, self > 0 else { return "--:--" }
        let total = Int(self)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

extension Array {
    /// Безопасное обращение по индексу: nil вместо падения.
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
