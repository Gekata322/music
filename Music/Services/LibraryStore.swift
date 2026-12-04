//
//  LibraryStore.swift
//  Music
//
//  Локальная медиатека: избранное, история прослушивания и плейлисты.
//  Всё хранится на устройстве в JSON-файле (Documents/library.json) —
//  ни Spotify, ни какой-либо сервер не нужны.
//

import Foundation

// MARK: - Модели хранения

/// Плейлист, сохранённый на устройстве.
struct SavedPlaylist: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var tracks: [Track]
    var createdAt: Date
    /// Ссылка-источник, если плейлист импортирован из YouTube (иначе nil).
    var sourceURL: String?

    init(id: UUID = UUID(),
         name: String,
         tracks: [Track],
         createdAt: Date = Date(),
         sourceURL: String? = nil) {
        self.id = id
        self.name = name
        self.tracks = tracks
        self.createdAt = createdAt
        self.sourceURL = sourceURL
    }
}

/// Полный слепок медиатеки для сериализации на диск.
struct LibraryData: Codable {
    var favorites: [Track] = []
    var history: [Track] = []
    var playlists: [SavedPlaylist] = []
}

// MARK: - Хранилище

@MainActor
final class LibraryStore: ObservableObject {

    @Published private(set) var favorites: [Track] = []
    @Published private(set) var history: [Track] = []
    @Published private(set) var playlists: [SavedPlaylist] = []

    private let fileURL: URL
    private let maxHistoryCount = 200

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        fileURL = documents.appendingPathComponent("library.json")
        loadFromDisk()
    }

    // MARK: Избранное

    func isFavorite(_ track: Track) -> Bool {
        favorites.contains { $0.videoId == track.videoId }
    }

    func toggleFavorite(_ track: Track) {
        if let index = favorites.firstIndex(where: { $0.videoId == track.videoId }) {
            favorites.remove(at: index)
        } else {
            favorites.insert(track, at: 0)
        }
        saveToDisk()
    }

    // MARK: История

    func addToHistory(_ track: Track) {
        history.removeAll { $0.videoId == track.videoId }
        history.insert(track, at: 0)
        if history.count > maxHistoryCount {
            history = Array(history.prefix(maxHistoryCount))
        }
        saveToDisk()
    }

    func clearHistory() {
        guard !history.isEmpty else { return }
        history = []
        saveToDisk()
    }

    // MARK: Плейлисты

    @discardableResult
    func createPlaylist(name: String, tracks: [Track] = [], sourceURL: String? = nil) -> SavedPlaylist {
        let playlist = SavedPlaylist(name: name, tracks: tracks, sourceURL: sourceURL)
        playlists.insert(playlist, at: 0)
        saveToDisk()
        return playlist
    }

    func addTracks(_ tracks: [Track], to playlistID: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        var playlist = playlists[index]
        var added = 0
        for track in tracks where !playlist.tracks.contains(where: { $0.videoId == track.videoId }) {
            playlist.tracks.append(track)
            added += 1
        }
        guard added > 0 else { return }
        playlists[index] = playlist
        saveToDisk()
    }

    func removeTrack(videoId: String, from playlistID: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[index].tracks.removeAll { $0.videoId == videoId }
        saveToDisk()
    }

    func renamePlaylist(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = trimmed
        saveToDisk()
    }

    func deletePlaylist(_ id: UUID) {
        playlists.removeAll { $0.id == id }
        saveToDisk()
    }

    func playlist(withID id: UUID) -> SavedPlaylist? {
        playlists.first { $0.id == id }
    }

    // MARK: Диск

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let loaded = try? decoder.decode(LibraryData.self, from: data) else { return }
        favorites = loaded.favorites
        history = loaded.history
        playlists = loaded.playlists
    }

    private func saveToDisk() {
        let payload = LibraryData(favorites: favorites, history: history, playlists: playlists)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }
}
