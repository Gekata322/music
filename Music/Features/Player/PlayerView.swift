//
//  PlayerView.swift
//  Music
//
//  Полноэкранный плеер: обложка, перемотка, управление и очередь.
//  Звук играет прямо в приложении через AVPlayer (AudioPlayerService).
//

import SwiftUI

struct PlayerView: View {
    @ObservedObject private var player = AppServices.shared.player
    @ObservedObject private var library = AppServices.shared.library
    @Environment(\.dismiss) private var dismiss

    @State private var isSeekEditing = false
    @State private var seekPreview: Double = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Spacer(minLength: 8)

            if let track = player.currentTrack {
                artwork(for: track)
                trackInfo(for: track)
            } else {
                emptyArtwork
            }

            seekSection
            controls

            if let track = player.currentTrack {
                auxControls(for: track)
            }

            Spacer(minLength: 0)

            if player.queue.count > 1 {
                queueSection
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
        .errorAlert($player.playbackError)
    }

    // MARK: Шапка

    private var header: some View {
        VStack(spacing: 10) {
            Capsule()
                .fill(Color.white.opacity(0.3))
                .frame(width: 40, height: 5)
                .padding(.top, 8)

            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.title3.weight(.semibold))
                }
                Spacer()
                Text("Играет сейчас")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Color.clear.frame(width: 24, height: 24)
            }
        }
    }

    // MARK: Обложка и названия

    private func artwork(for track: Track) -> some View {
        // Обложка в максимальном разрешении: в полный экран сжатое превью
        // (320px) заметно мылится, поэтому сначала грузим maxresdefault
        // (1280×720), при неудаче — исходную ссылку.
        TrackCover(url: track.thumbnailURL.flatMap(URL.init(string:)), size: 300, highRes: true)
            .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
            .padding(.vertical, 16)
    }

    private var emptyArtwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white.opacity(0.06))
                .frame(width: 300, height: 300)
            Image(systemName: "music.note")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 16)
    }

    private func trackInfo(for track: Track) -> some View {
        VStack(spacing: 6) {
            Text(track.title)
                .font(.title2.bold())
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text(track.artist.isEmpty ? "YouTube" : track.artist)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
    }

    // MARK: Повтор и избранное

    /// Кнопки под управлением: добавить играющий трек в избранное
    /// и включить его повтор.
    private func auxControls(for track: Track) -> some View {
        HStack {
            Button {
                library.toggleFavorite(track)
            } label: {
                Image(systemName: library.isFavorite(track) ? "star.fill" : "star")
                    .font(.title3)
                    .foregroundStyle(library.isFavorite(track) ? Theme.accent : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(library.isFavorite(track) ? "Убрать из избранного" : "В избранное")

            Spacer()

            Button {
                player.toggleRepeat()
            } label: {
                Image(systemName: player.isRepeatTrackEnabled ? "repeat.1" : "repeat")
                    .font(.title3)
                    .foregroundStyle(player.isRepeatTrackEnabled ? Theme.accent : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Повтор трека")
        }
        .padding(.top, 12)
    }

    // MARK: Перемотка

    private var seekSection: some View {
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { isSeekEditing ? seekPreview : player.currentTime },
                    set: { newValue in
                        isSeekEditing = true
                        seekPreview = newValue
                    }
                ),
                in: 0...max(player.duration, 1)
            ) { editing in
                if !editing {
                    player.seek(to: seekPreview)
                    isSeekEditing = false
                }
            }
            .tint(Theme.accent)

            HStack {
                Text(player.currentTime.clockString)
                Spacer()
                Text(player.duration.clockString)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.top, 10)
    }

    // MARK: Управление

    private var controls: some View {
        HStack(spacing: 44) {
            Button {
                player.playPreviousTrack()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.title2)
            }

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 74))
                        .foregroundStyle(Theme.accent)
                    if player.isResolving || (player.isBuffering && !player.isPlaying) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                    }
                }
            }

            Button {
                player.playNextTrack()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title2)
            }
            .disabled(player.queueIndex + 1 >= player.queue.count)
        }
        .buttonStyle(.plain)
        .padding(.top, 14)
    }

    // MARK: Очередь

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Очередь (\(player.queue.count))")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(player.queue.enumerated()), id: \.element.videoId) { index, track in
                        Button {
                            player.play(tracks: player.queue, startingAt: index)
                        } label: {
                            HStack(spacing: 10) {
                                Text("\(index + 1)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(track.title)
                                        .font(.footnote)
                                        .lineLimit(1)
                                        .foregroundStyle(index == player.queueIndex ? Theme.accent : Color.primary)
                                    Text(track.artist)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if index == player.queueIndex {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .font(.caption2)
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 190)
        }
        .padding(.top, 6)
    }
}
