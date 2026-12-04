//
//  AIDJView.swift
//  Music
//
//  Таб «ИИ-Диджей»: два режима (микс из медиатеки / генерация нового
//  плейлиста по запросу), текстовый запрос и результат с действиями.
//

import SwiftUI

struct AIDJView: View {
    @StateObject private var model = AIDJViewModel()
    @State private var isSettingsShown = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    modePicker
                    requestField
                    suggestionChips
                    countSlider
                    runButton

                    if model.phase == .thinking || model.phase == .searching {
                        statusSection
                    }

                    if model.phase == .ready {
                        resultSection
                    }
                }
                .padding(16)
            }
            .navigationTitle("ИИ-Диджей")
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
            .withMiniPlayer()
        }
        .errorAlert($model.errorMessage)
        .infoAlert($model.infoMessage)
    }

    // MARK: Ввод

    private var modePicker: some View {
        Picker("Режим", selection: $model.mode) {
            ForEach(AIDJViewModel.Mode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    private var requestField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.mode == .fromLibrary
                 ? "Что подобрать из твоей медиатеки?"
                 : "Какой плейлист придумать?")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            TextField("Например: спокойный вечер под дождь", text: $model.requestText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
        }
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

    private var countSlider: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Сколько треков")
                    .font(.subheadline)
                Spacer()
                Text("\(Int(model.trackCount))")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Theme.accent)
            }
            Slider(value: $model.trackCount, in: 5...25, step: 1)
                .tint(Theme.accent)
        }
    }

    private var runButton: some View {
        Button {
            model.run()
        } label: {
            HStack(spacing: 8) {
                if model.isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(model.phase == .searching ? "Ищем треки…" : "ИИ думает…")
                } else {
                    Image(systemName: "sparkles")
                    Text(model.mode == .fromLibrary ? "Собрать микс" : "Придумать и включить")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.isBusy)
    }

    private var statusSection: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(model.statusLine)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Результат

    private var resultSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            summaryCard
            resultActions

            VStack(spacing: 10) {
                ForEach(Array(model.resultTracks.enumerated()), id: \.element.videoId) { index, track in
                    TrackRow(index: index + 1, track: track)
                }
            }

            if model.missedCount > 0 {
                Text("Не нашлось в YouTube: \(model.missedCount) из \(model.requestedCount)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.resultComment.isEmpty {
                Text("«\(model.resultComment)»")
                    .font(.subheadline)
            }
            Text(model.resultProvider)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private var resultActions: some View {
        HStack(spacing: 12) {
            if model.mode == .fromLibrary {
                Button {
                    model.playResult()
                } label: {
                    Label("Слушать", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Label("Играет очередь", systemImage: "speaker.wave.2.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity)
            }

            Button {
                model.saveResultToPlaylist()
            } label: {
                Label("В плейлист", systemImage: "plus.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }
}
