//
//  SearchView.swift
//  Music
//
//  Таб «Поиск»: поиск треков YouTube Music через зеркала Piped/Invidious
//  (или YouTube Data API, если задан ключ). Тап по треку — играет с этого
//  места, долгое нажатие — очередь / избранное / плейлист.
//

import SwiftUI

struct SearchView: View {
    @ObservedObject private var player = AppServices.shared.player
    @ObservedObject private var library = AppServices.shared.library
    private let youTube = AppServices.shared.youTube

    @State private var searchText = ""
    @State private var results: [Track] = []
    @State private var isSearching = false
    @State private var didSearch = false
    @State private var errorMessage: String?
    @State private var isSettingsShown = false
    @State private var isCreatePlaylistShown = false
    @State private var newPlaylistName = ""
    @State private var pendingTrackForPlaylist: Track?

    var body: some View {
        NavigationStack {
            Group {
                if isSearching && results.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if results.isEmpty {
                    emptyState
                } else {
                    resultsList
                }
            }
            .navigationTitle("Поиск")
            .searchable(text: $searchText, prompt: "Трек, исполнитель или альбом")
            .onSubmit(of: .search) { performSearch() }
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
            .sheet(isPresented: $isSettingsShown) {
                SettingsView()
            }
            .alert("Новый плейлист", isPresented: $isCreatePlaylistShown) {
                TextField("Название", text: $newPlaylistName)
                Button("Создать") { createPlaylistFromPending() }
                Button("Отмена", role: .cancel) { pendingTrackForPlaylist = nil }
            }
            .errorAlert($errorMessage)
            .withMiniPlayer()
        }
    }

    // MARK: Состояния

    @ViewBuilder
    private var emptyState: some View {
        if didSearch {
            EmptyStateView(
                systemImage: "magnifyingglass",
                title: "Ничего не найдено",
                message: "Попробуй другой запрос или проверь зеркала в Настройках."
            )
        } else {
            EmptyStateView(
                systemImage: "music.mic",
                title: "Найди любую музыку",
                message: "Поиск идёт через публичные зеркала YouTube Music. Введи название трека или исполнителя."
            )
        }
    }

    private var resultsList: some View {
        List {
            ForEach(Array(results.enumerated()), id: \.element.videoId) { index, track in
                Button {
                    player.play(tracks: results, startingAt: index)
                } label: {
                    TrackRow(
                        index: index + 1,
                        track: track,
                        isCurrent: player.currentTrack?.videoId == track.videoId,
                        showsFavoriteBadge: library.isFavorite(track)
                    )
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button {
                        player.playNext(track)
                    } label: {
                        Label("Играть следующим", systemImage: "text.insert")
                    }
                    Button {
                        player.appendToQueue(track)
                    } label: {
                        Label("В конец очереди", systemImage: "plus.circle")
                    }
                    Button {
                        library.toggleFavorite(track)
                    } label: {
                        Label(
                            library.isFavorite(track) ? "Убрать из избранного" : "В избранное",
                            systemImage: library.isFavorite(track) ? "star.slash" : "star"
                        )
                    }
                    playlistMenu(for: track)
                }
            }
        }
        .listStyle(.plain)
    }

    @ViewBuilder
    private func playlistMenu(for track: Track) -> some View {
        Menu {
            ForEach(library.playlists) { playlist in
                Button(playlist.name) {
                    library.addTracks([track], to: playlist.id)
                }
            }
            Divider()
            Button {
                pendingTrackForPlaylist = track
                newPlaylistName = ""
                isCreatePlaylistShown = true
            } label: {
                Label("Новый плейлист…", systemImage: "plus")
            }
        } label: {
            Label("В плейлист", systemImage: "music.note.list")
        }
    }

    // MARK: Действия

    private func performSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        Task { @MainActor in
            isSearching = true
            defer { isSearching = false }
            do {
                results = try await youTube.search(query)
                didSearch = true
            } catch {
                errorMessage = error.userMessage
                didSearch = true
            }
        }
    }

    private func createPlaylistFromPending() {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            pendingTrackForPlaylist = nil
            return
        }
        let playlist = library.createPlaylist(name: name)
        if let track = pendingTrackForPlaylist {
            library.addTracks([track], to: playlist.id)
        }
        pendingTrackForPlaylist = nil
    }
}
