//
//  AIDJViewModel.swift
//  Music
//
//  ViewModel таба «ИИ-Диджей»: источник треков (медиатека / топ / плейлист),
//  текстовый запрос, вызов AIDJService и действия с результатом
//  (воспроизвести подборку через Spotify Connect / сохранить как плейлист).
//

import Foundation

// MARK: - Источник треков для ИИ

enum AIDJSource: Hashable {
    case saved
    case top
    case playlist(id: String, name: String)

    var displayName: String {
        switch self {
        case .saved: return "Сохранённые треки"
        case .top: return "Топ треков"
        case .playlist(_, let name): return "Плейлист «\(name)»"
        }
    }
}

// MARK: - ViewModel

@MainActor
final class AIDJViewModel: ObservableObject {

    /// Фазы работы: готовим библиотеку -> спрашиваем ИИ -> показываем результат.
    enum Phase: Equatable {
        case idle
        case loadingLibrary
        case askingAI
        case ready
    }

    // MARK: Состояние для UI

    @Published var requestText = ""
    @Published private(set) var source: AIDJSource = .saved
    @Published private(set) var phase: Phase = .idle

    @Published private(set) var resultTracks: [SpotifyTrack] = []
    @Published private(set) var resultComment = ""
    @Published private(set) var resultProvider = ""
    @Published private(set) var ignoredSuggestions = 0

    @Published private(set) var playlists: [SpotifyPlaylist] = []
    @Published private(set) var isPlaylistsLoading = false

    @Published private(set) var isBusy = false      // воспроизведение / создание плейлиста
    @Published var errorMessage: String?
    @Published var infoMessage: String?

    /// Готовые подсказки-чипсы под полем запроса.
    static let suggestions = [
        "Энергичная тренировка",
        "Спокойный вечер с книгой",
        "Дождь за окном и кофе",
        "Часовая поездка за город",
        "Что-то редкое и новое",
        "Музыка для концентрации"
    ]

    private let api = AppServices.shared.apiService
    private let ai = AppServices.shared.aiService

    /// Кэш библиотек по источникам, чтобы не перекачивать одни и те же треки.
    private var libraryCache: [AIDJSource: [SpotifyTrack]] = [:]

    // MARK: Источник и плейлисты

    func setSource(_ newSource: AIDJSource) {
        source = newSource
    }

    func loadPlaylistsIfNeeded() {
        guard playlists.isEmpty, !isPlaylistsLoading else { return }
        isPlaylistsLoading = true
        Task { @MainActor in
            defer { isPlaylistsLoading = false }
            do {
                playlists = try await api.fetchPlaylists().items
            } catch {
                errorMessage = error.userMessage
            }
        }
    }

    // MARK: Подбор

    func run() {
        guard phase == .idle || phase == .ready else { return }
        Task { @MainActor in
            phase = .loadingLibrary
            do {
                let tracks = try await library(for: source)
                phase = .askingAI
                let result = try await ai.selectTracks(from: tracks, userRequest: requestText)

                // Сопоставляем ID с объектами треков, сохраняя порядок от ИИ
                var byID: [String: SpotifyTrack] = [:]
                for track in tracks {
                    byID[track.bareSpotifyID] = track
                }
                resultTracks = result.trackIDs.compactMap { byID[$0] }
                resultComment = result.comment
                resultProvider = "\(result.provider.displayName) · \(result.model)"
                ignoredSuggestions = result.ignoredSuggestions
                phase = .ready
            } catch {
                errorMessage = error.userMessage
                phase = .idle
            }
        }
    }

    private func library(for source: AIDJSource) async throws -> [SpotifyTrack] {
        if let cached = libraryCache[source] { return cached }

        let tracks: [SpotifyTrack]
        switch source {
        case .saved:
            tracks = try await api.fetchAllSavedTracks()
        case .top:
            tracks = try await api.fetchTopTracks(limit: 50).items
        case .playlist(let id, _):
            tracks = try await api.fetchAllPlaylistTracks(playlistID: id)
        }

        libraryCache[source] = tracks
        return tracks
    }

    // MARK: Действия с результатом

    /// Играет подборку через Spotify Connect (нужен Premium).
    func playResult() {
        guard phase == .ready, !resultTracks.isEmpty else { return }
        perform {
            _ = try await self.api.resolveActiveDeviceID()
            try await self.api.startPlayback(trackURIs: self.resultTracks.map(\.uri))
            self.infoMessage = "Подборка играет в Spotify."
        }
    }

    /// Сохраняет подборку как новый приватный плейлист.
    func saveResultToPlaylist() {
        guard phase == .ready, !resultTracks.isEmpty else { return }
        let trimmedRequest = requestText.trimmingCharacters(in: .whitespaces)
        let name = trimmedRequest.isEmpty
            ? "ИИ-Диджей"
            : "ИИ-Диджей — \(String(trimmedRequest.prefix(40)))"
        let description = resultComment
        perform {
            let playlist = try await self.api.createPlaylistWithTracks(
                name: name,
                description: description,
                trackURIs: self.resultTracks.map(\.uri)
            )
            self.infoMessage = "Плейлист «\(playlist.name)» создан в твоём Spotify."
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        Task { @MainActor in
            isBusy = true
            defer { isBusy = false }
            do {
                try await action()
            } catch {
                errorMessage = error.userMessage
            }
        }
    }
}
