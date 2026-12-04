//
//  LibraryAndSettingsView.swift
//  Music
//
//  Шаг 5: таб «Медиатека и Настройки».
//  Медиатека: сохранённые треки, топ-треки и плейлисты с поиском.
//  Тап по треку — воспроизвести с этого места (Premium), долгое нажатие —
//  добавить в очередь. Шестерёнка в тулбаре открывает SettingsView
//  (аккаунт Spotify и настройки ИИ-диджея).
//

import SwiftUI

// MARK: - ViewModel

@MainActor
final class LibraryViewModel: ObservableObject {

    enum Section: String, CaseIterable, Identifiable {
        case savedTracks
        case topTracks
        case playlists

        var id: String { rawValue }

        var title: String {
            switch self {
            case .savedTracks: return "Треки"
            case .topTracks: return "Топ"
            case .playlists: return "Плейлисты"
            }
        }
    }

    // MARK: Состояние для UI

    @Published var section: Section = .savedTracks
    @Published var searchText = ""
    @Published private(set) var savedTracks: [SpotifyTrack] = []
    @Published private(set) var topTracks: [SpotifyTrack] = []
    @Published private(set) var playlists: [SpotifyPlaylist] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isPlayingCommand = false
    @Published var errorMessage: String?
    @Published var infoMessage: String?

    private let api = AppServices.shared.apiService
    private var loadedSections = Set<Section>()

    // MARK: Поиск

    private func matches(_ track: SpotifyTrack) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return true }
        return track.name.lowercased().contains(query)
            || track.artistNames.lowercased().contains(query)
            || track.album.name.lowercased().contains(query)
    }

    var filteredSavedTracks: [SpotifyTrack] { savedTracks.filter { matches($0) } }
    var filteredTopTracks: [SpotifyTrack] { topTracks.filter { matches($0) } }

    var filteredPlaylists: [SpotifyPlaylist] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return playlists }
        return playlists.filter { $0.name.lowercased().contains(query) }
    }

    // MARK: Загрузка данных

    func loadInitialSection() async {
        await loadSection(section)
    }

    func reloadCurrentSection() async {
        loadedSections.remove(section)
        await loadSection(section)
    }

    func loadSection(_ target: Section) async {
        guard !loadedSections.contains(target), !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            switch target {
            case .savedTracks:
                savedTracks = try await api.fetchAllSavedTracks()
            case .topTracks:
                topTracks = try await api.fetchTopTracks(limit: 50).items
            case .playlists:
                playlists = try await api.fetchPlaylists().items
            }
            loadedSections.insert(target)
        } catch {
            errorMessage = error.userMessage
        }
    }

    // MARK: Воспроизведение (управление требует Premium)

    /// Играет список треков, начиная с выбранного, через Spotify Connect.
    func play(tracks: [SpotifyTrack], startingAt index: Int) {
        guard tracks.indices.contains(index) else { return }
        let uris = Array(tracks[index...].map(\.uri))
        perform {
            _ = try await self.api.resolveActiveDeviceID()
            try await self.api.startPlayback(trackURIs: uris)
            self.infoMessage = "Играет с трека «\(tracks[index].name)»."
        }
    }

    /// Добавляет трек в конец очереди Spotify (Premium).
    func addToQueue(track: SpotifyTrack) {
        perform {
            let deviceID = try await self.api.resolveActiveDeviceID()
            try await self.api.addToQueue(trackURI: track.uri, deviceID: deviceID)
            self.infoMessage = "«\(track.name)» добавлен в очередь."
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !isPlayingCommand else { return }
        Task { @MainActor in
            isPlayingCommand = true
            defer { isPlayingCommand = false }
            do {
                try await action()
            } catch {
                errorMessage = error.userMessage
            }
        }
    }
}

// MARK: - Экран

struct LibraryAndSettingsView: View {
    @StateObject private var model = LibraryViewModel()
    @State private var isSettingsShown = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Раздел", selection: $model.section) {
                    ForEach(LibraryViewModel.Section.allCases) { section in
                        Text(section.title).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 4)

                content
            }
            .navigationTitle("Медиатека")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        isSettingsShown = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Настройки")
                }
            }
            .searchable(
                text: $model.searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Название, исполнитель, альбом"
            )
            .task { await model.loadInitialSection() }
            .refreshable { await model.reloadCurrentSection() }
            .sheet(isPresented: $isSettingsShown) {
                SettingsView()
            }
            .errorAlert($model.errorMessage)
            .infoAlert($model.infoMessage)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.section {
        case .savedTracks:
            trackList(
                model.filteredSavedTracks,
                emptyTitle: "Медиатека пуста",
                emptyMessage: "Добавь треки в «Мне нравится» в Spotify — они появятся здесь."
            )
        case .topTracks:
            trackList(
                model.filteredTopTracks,
                emptyTitle: "Нет топ-треков",
                emptyMessage: "Самые прослушиваемые треки появятся здесь после того, как ты послушаешь музыку в Spotify."
            )
        case .playlists:
            playlistsList
        }
    }

    private func trackList(_ tracks: [SpotifyTrack], emptyTitle: String, emptyMessage: String) -> some View {
        Group {
            if model.isLoading && tracks.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tracks.isEmpty {
                EmptyStateView(title: emptyTitle, message: emptyMessage)
            } else {
                List {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                        Button {
                            model.play(tracks: tracks, startingAt: index)
                        } label: {
                            TrackRow(index: index + 1, track: track)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                model.addToQueue(track: track)
                            } label: {
                                Label("В очередь", systemImage: "text.line.first.and.arrowtriangle.forward")
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var playlistsList: some View {
        Group {
            if model.isLoading && model.playlists.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.playlists.isEmpty {
                EmptyStateView(
                    title: "Плейлистов нет",
                    message: "Создай плейлист в Spotify или сохрани подборку ИИ-диджея — вкладка «ИИ-Диджей»."
                )
            } else {
                List {
                    ForEach(model.filteredPlaylists) { playlist in
                        NavigationLink(value: playlist) {
                            HStack(spacing: 12) {
                                TrackCover(url: playlist.images?.first.flatMap { URL(string: $0.url) })
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(playlist.name)
                                        .lineLimit(1)
                                    Text(playlist.tracks.map { "Треков: \($0.total)" } ?? "Плейлист")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .navigationDestination(for: SpotifyPlaylist.self) { playlist in
                    PlaylistDetailView(playlist: playlist)
                }
            }
        }
    }
}

// MARK: - Треки плейлиста

@MainActor
final class PlaylistDetailViewModel: ObservableObject {

    @Published private(set) var tracks: [SpotifyTrack] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isPlayingCommand = false
    @Published var errorMessage: String?
    @Published var infoMessage: String?

    private let playlistID: String
    private let api = AppServices.shared.apiService

    init(playlistID: String) {
        self.playlistID = playlistID
    }

    func loadIfNeeded() async {
        guard tracks.isEmpty, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            tracks = try await api.fetchAllPlaylistTracks(playlistID: playlistID)
        } catch {
            errorMessage = error.userMessage
        }
    }

    func reload() async {
        tracks = []
        await loadIfNeeded()
    }

    func play(from index: Int) {
        guard tracks.indices.contains(index) else { return }
        let uris = Array(tracks[index...].map(\.uri))
        perform {
            _ = try await self.api.resolveActiveDeviceID()
            try await self.api.startPlayback(trackURIs: uris)
            self.infoMessage = "Играет с трека «\(self.tracks[index].name)»."
        }
    }

    func addToQueue(track: SpotifyTrack) {
        perform {
            let deviceID = try await self.api.resolveActiveDeviceID()
            try await self.api.addToQueue(trackURI: track.uri, deviceID: deviceID)
            self.infoMessage = "«\(track.name)» добавлен в очередь."
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !isPlayingCommand else { return }
        Task { @MainActor in
            isPlayingCommand = true
            defer { isPlayingCommand = false }
            do {
                try await action()
            } catch {
                errorMessage = error.userMessage
            }
        }
    }
}

struct PlaylistDetailView: View {
    let playlist: SpotifyPlaylist
    @StateObject private var model: PlaylistDetailViewModel

    init(playlist: SpotifyPlaylist) {
        self.playlist = playlist
        _model = StateObject(wrappedValue: PlaylistDetailViewModel(playlistID: playlist.id))
    }

    var body: some View {
        Group {
            if model.isLoading && model.tracks.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.tracks.isEmpty {
                EmptyStateView(title: "Пусто", message: "В этом плейлисте пока нет треков.")
            } else {
                List {
                    Section {
                        Button {
                            model.play(from: 0)
                        } label: {
                            Label("Слушать плейлист", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    }

                    Section {
                        ForEach(Array(model.tracks.enumerated()), id: \.offset) { index, track in
                            Button {
                                model.play(from: index)
                            } label: {
                                TrackRow(index: index + 1, track: track)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    model.addToQueue(track: track)
                                } label: {
                                    Label("В очередь", systemImage: "text.line.first.and.arrowtriangle.forward")
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadIfNeeded() }
        .refreshable { await model.reload() }
        .errorAlert($model.errorMessage)
        .infoAlert($model.infoMessage)
    }
}
