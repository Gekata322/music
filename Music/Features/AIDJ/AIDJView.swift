//
//  AIDJView.swift
//  Music
//
//  Таб «ИИ-Диджей»: текстовый запрос, источник треков, результат подбора
//  (объяснение ИИ + список) и действия «Слушать» / «В плейлист».
//

import SwiftUI

struct AIDJView: View {
    @StateObject private var model = AIDJViewModel()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    requestField
                    suggestionChips
                    sourceMenu
                    runButton

                    if model.phase == .ready {
                        resultSection
                    }
                }
                .padding(16)
            }
            .navigationTitle("ИИ-Диджей")
        }
        .errorAlert($model.errorMessage)
        .infoAlert($model.infoMessage)
    }

    // MARK: Ввод запроса

    private var requestField: some View {
        TextField("Например: спокойный вечер под дождь", text: $model.requestText, axis: .vertical)
            .lineLimit(1...4)
            .textFieldStyle(.roundedBorder)
    }

    private var suggestionChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(AIDJViewModel.suggestions, id: \.self) { suggestion in
                    Button(suggestion) {
                        model.requestText = suggestion
                    }
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
            }
        }
    }

    // MARK: Источник треков

    private var sourceMenu: some View {
        Menu {
            Button("Сохранённые треки") { model.setSource(.saved) }
            Button("Топ треков") { model.setSource(.top) }

            Section("Плейлисты") {
                if model.playlists.isEmpty {
                    Button(model.isPlaylistsLoading ? "Загрузка…" : "Плейлистов нет") {}
                        .disabled(true)
                }
                ForEach(model.playlists) { playlist in
                    Button(playlist.name) {
                        model.setSource(.playlist(id: playlist.id, name: playlist.name))
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                Text("Источник: \(model.source.displayName)")
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.08), in: Capsule())
        }
        .onAppear { model.loadPlaylistsIfNeeded() }
    }

    // MARK: Запуск подбора

    private var runButton: some View {
        Button {
            model.run()
        } label: {
            HStack(spacing: 8) {
                if model.phase == .loadingLibrary || model.phase == .askingAI {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(model.phase == .loadingLibrary ? "Готовим медиатеку…" : "ИИ выбирает треки…")
                } else {
                    Image(systemName: "sparkles")
                    Text("Подобрать треки")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.phase == .loadingLibrary || model.phase == .askingAI)
    }

    // MARK: Результат

    private var resultSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !model.resultComment.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("«\(model.resultComment)»")
                        .font(.subheadline)

                    HStack {
                        Text(model.resultProvider)
                        if model.ignoredSuggestions > 0 {
                            Text("· отброшено неверных ID: \(model.ignoredSuggestions)")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            }

            resultActions

            VStack(spacing: 10) {
                ForEach(Array(model.resultTracks.enumerated()), id: \.offset) { index, track in
                    TrackRow(index: index + 1, track: track)
                }
            }
        }
    }

    private var resultActions: some View {
        HStack(spacing: 12) {
            Button {
                model.playResult()
            } label: {
                Label("Слушать", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button {
                model.saveResultToPlaylist()
            } label: {
                Label("В плейлист", systemImage: "plus.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .disabled(model.isBusy)
    }
}
