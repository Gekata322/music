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
