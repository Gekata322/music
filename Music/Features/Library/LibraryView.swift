//
//  LibraryView.swift
//  Music
//
//  Таб «Медиатека»: избранное, история прослушивания и плейлисты,
//  хранящиеся на устройстве. Импорт публичных плейлистов YouTube по ссылке.
//

import SwiftUI

struct LibraryView: View {
    @ObservedObject private var player = AppServices.shared.player
    @ObservedObject private var library = AppServices.shared.library

    @State private var searchText = ""
    @State private var isSettingsShown = false
    @State private var isImportSheetShown = false
    @State private var isCreatePlaylistShown = false
    @State private var newPlaylistName = ""
    @State private var isRenameShown = false
    @State private var renameTarget: SavedPlaylist?
    @State private var renameText = ""
    @State private var errorMessage: String?
    @State private var infoMessage: String?

    var body: some View {
        NavigationStack {
            List {
                favoritesSection
                historySection
                playlistsSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Медиатека")
            .searchable(text: $searchText, prompt: "Фильтр по названию или исполнителю")
            .navigationDestination(for: SavedPlaylist.self) { playlist in
                PlaylistDetailView(playlistID: playlist.id)
            }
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
            .sheet(isPresented: $isImportSheetShown) {
                ImportPlaylistSheet()
            }
            .alert("Новый плейлист", isPresented: $isCreatePlaylistShown) {
                TextField("Название", text: $newPlaylistName)
                Button("Создать") {
                    let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        library.createPlaylist(name: name)
                    }
                }
                Button("Отмена", role: .cancel) {}
            }
            .alert("Переименовать плейлист", isPresented: $isRenameShown) {
                TextField("Название", text: $renameText)
                Button("Сохранить") {
                    if let target = renameTarget {
                        library.renamePlaylist(target.id, to: renameText)
                    }
                    renameTarget = nil
                }
                Button("Отмена", role: .cancel) { renameTarget = nil }
            }
            .errorAlert($errorMessage)
            .infoAlert($infoMessage)
            .withMiniPlayer()
        }
    }

    // MARK: Фильтрация

    private var normalizedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func filterTracks(_ tracks: [Track]) -> [Track] {
        let query = normalizedQuery
        guard !query.isEmpty else { return tracks }
        return tracks.filter {
            $0.title.lowercased().contains(query) || $0.artist.lowercased().contains(query)
        }
    }

    private var filteredFavorites: [Track] { filterTracks(library.favorites) }
    private var filteredHistory: [Track] { filterTracks(library.history) }

    private var filteredPlaylists: [SavedPlaylist] {
        let query = normalizedQuery
        guard !query.isEmpty else { return library.playlists }
        return library.playlists.filter { $0.name.lowercased().contains(query) }
    }

    // MARK: Избранное

    private var favoritesSection: some View {
        Section {
            if filteredFavorites.isEmpty {
                Text(library.favorites.isEmpty
                     ? "Отмечай треки звёздочкой в поиске — они соберутся здесь."
                     : "Ничего не найдено")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(filteredFavorites.enumerated()), id: \.element.videoId) { index, track in
                    trackButton(track, list: filteredFavorites, index: index)
                }
            }
        } header: {
            Text("Избранное (\(library.favorites.count))")
        }
    }

    // MARK: История

    private var historySection: some View {
        Section {
            if filteredHistory.isEmpty {
                Text("Здесь появятся прослушанные треки.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(filteredHistory.prefix(50).enumerated()), id: \.element.videoId) { index, track in
                    trackButton(track, list: filteredHistory, index: index)
                }
                Button(role: .destructive) {
                    library.clearHistory()
                } label: {
                    Label("Очистить историю", systemImage: "trash")
                }
            }
        } header: {
            Text("История")
        }
    }

    // MARK: Плейлисты

    private var playlistsSection: some View {
        Section {
            Button {
                newPlaylistName = ""
                isCreatePlaylistShown = true
            } label: {
                Label("Создать плейлист", systemImage: "plus.circle.fill")
            }

            Button {
                isImportSheetShown = true
            } label: {
                Label("Импорт плейлиста по ссылке", systemImage: "arrow.down.doc")
            }

            if filteredPlaylists.isEmpty {
                Text(library.playlists.isEmpty ? "Плейлистов пока нет." : "Ничего не найдено")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredPlaylists) { playlist in
                    NavigationLink(value: playlist) {
                        HStack(spacing: 12) {
                            Image(systemName: "music.note.list")
                                .font(.title3)
                                .foregroundStyle(Theme.accent)
                                .frame(width: 44, height: 44)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(playlist.name)
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                Text(playlistSubtitle(playlist))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .contextMenu {
                        Button {
                            renameTarget = playlist
                            renameText = playlist.name
                            isRenameShown = true
                        } label: {
                            Label("Переименовать", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            library.deletePlaylist(playlist.id)
                        } label: {
                            Label("Удалить плейлист", systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            Text("Плейлисты (\(library.playlists.count))")
        } footer: {
            Text("Плейлисты хранятся только на этом устройстве.")
        }
    }

    private func playlistSubtitle(_ playlist: SavedPlaylist) -> String {
        var parts: [String] = ["Треков: \(playlist.tracks.count)"]
        if playlist.sourceURL != nil {
            parts.append("импорт")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Общая строка трека

    private func trackButton(_ track: Track, list: [Track], index: Int) -> some View {
        Button {
            player.play(tracks: list, startingAt: index)
        } label: {
            TrackRow(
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
            if library.isFavorite(track) {
                Button(role: .destructive) {
                    library.toggleFavorite(track)
                } label: {
                    Label("Убрать из избранного", systemImage: "star.slash")
                }
            }
        }
    }
}

// MARK: - Детали плейлиста

struct PlaylistDetailView: View {
    let playlistID: UUID
    @ObservedObject private var player = AppServices.shared.player
    @ObservedObject private var library = AppServices.shared.library

    @State private var isRenameShown = false
    @State private var renameText = ""
    @State private var infoMessage: String?

    private var playlist: SavedPlaylist? {
        library.playlists.first { $0.id == playlistID }
    }

    var body: some View {
        Group {
            if let playlist {
                content(playlist)
            } else {
                EmptyStateView(title: "Плейлист удалён", message: "Этот плейлист больше не существует.")
            }
        }
        .navigationTitle(playlist?.name ?? "Плейлист")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                playlistMenu
            }
        }
        .alert("Переименовать плейлист", isPresented: $isRenameShown) {
            TextField("Название", text: $renameText)
            Button("Сохранить") {
                library.renamePlaylist(playlistID, to: renameText)
            }
            Button("Отмена", role: .cancel) {}
        }
        .infoAlert($infoMessage)
        .withMiniPlayer()
    }

    @ViewBuilder
    private func content(_ playlist: SavedPlaylist) -> some View {
        if playlist.tracks.isEmpty {
            EmptyStateView(
                title: "Пусто",
                message: "Добавь треки через поиск: долгое нажатие → «В плейлист»."
            )
        } else {
            List {
                Section {
                    Button {
                        player.play(tracks: playlist.tracks, startingAt: 0)
                        infoMessage = "Играет плейлист «\(playlist.name)»."
                    } label: {
                        Label("Слушать плейлист", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                Section {
                    ForEach(Array(playlist.tracks.enumerated()), id: \.element.videoId) { index, track in
                        Button {
                            player.play(tracks: playlist.tracks, startingAt: index)
                        } label: {
                            TrackRow(
                                index: index + 1,
                                track: track,
                                isCurrent: player.currentTrack?.videoId == track.videoId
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
                                Label(library.isFavorite(track) ? "Убрать из избранного" : "В избранное",
                                      systemImage: library.isFavorite(track) ? "star.slash" : "star")
                            }
                            Button(role: .destructive) {
                                library.removeTrack(videoId: track.videoId, from: playlist.id)
                            } label: {
                                Label("Удалить из плейлиста", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private var playlistMenu: some View {
        Menu {
            Button {
                renameText = playlist?.name ?? ""
                isRenameShown = true
            } label: {
                Label("Переименовать", systemImage: "pencil")
            }
            Button(role: .destructive) {
                if let playlist {
                    library.deletePlaylist(playlist.id)
                }
            } label: {
                Label("Удалить плейлист", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }
}

// MARK: - Импорт плейлиста по ссылке

struct ImportPlaylistSheet: View {
    @ObservedObject private var library = AppServices.shared.library
    private let youTube = AppServices.shared.youTube
    @Environment(\.dismiss) private var dismiss

    @State private var linkText = ""
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://www.youtube.com/playlist?list=…", text: $linkText)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("Ссылка на плейлист")
                } footer: {
                    Text("Поддерживаются ссылки youtube.com/playlist?list=…, music.youtube.com и идентификатор, начинающийся с PL. Смешанные подборки (Mix) импортировать нельзя.")
                }

                Section {
                    Button {
                        importPlaylist()
                    } label: {
                        HStack {
                            if isLoading {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.down.doc.fill")
                            }
                            Text(isLoading ? "Импортируем…" : "Импортировать")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoading || linkText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }
            .navigationTitle("Импорт плейлиста")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .errorAlert($errorMessage)
        }
    }

    private func importPlaylist() {
        let link = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { return }
        Task { @MainActor in
            isLoading = true
            defer { isLoading = false }
            do {
                let (name, tracks) = try await youTube.fetchPlaylist(from: link)
                guard !tracks.isEmpty else {
                    errorMessage = "В плейлисте не нашлось ни одного трека."
                    return
                }
                library.createPlaylist(name: name.isEmpty ? "Импорт" : name,
                                       tracks: tracks,
                                       sourceURL: link)
                dismiss()
            } catch {
                errorMessage = error.userMessage
            }
        }
    }
}
