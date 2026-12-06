//
//  MiniPlayerBar.swift
//  Music
//
//  Компактная плашка играющего трека, закреплённая над панелью вкладок.
//  Тап по плашке открывает полноэкранный плеер (PlayerView).
//

import SwiftUI

struct MiniPlayerBar: View {
    @ObservedObject private var player = AppServices.shared.player
    @State private var isFullPlayerShown = false

    var body: some View {
        Group {
            if let track = player.currentTrack {
                bar(track)
            }
        }
    }

    @ViewBuilder
    private func bar(_ track: Track) -> some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.12))
                    Rectangle()
                        .fill(Theme.accent)
                        .frame(width: proxy.size.width * progressFraction)
                }
            }
            .frame(height: 3)

            HStack(spacing: 12) {
                // Компактная обложка (mqdefault / t200x200): мини-плеер
                // появляется быстрее, 42pt маленькое разрешение не отличить.
                TrackCover(url: track.smallThumbnailURL, size: 42)

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button {
                    player.togglePlayPause()
                } label: {
                    Group {
                        if player.isResolving {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title3)
                        }
                    }
                    .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)

                Button {
                    player.playNextTrack()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.body)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .disabled(player.queueIndex + 1 >= player.queue.count)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.bar, in: RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture { isFullPlayerShown = true }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
        .shadow(color: .black.opacity(0.35), radius: 10, y: 2)
        .fullScreenCover(isPresented: $isFullPlayerShown) {
            PlayerView()
        }
    }

    private var progressFraction: Double {
        guard player.duration > 0 else { return 0 }
        return min(max(player.currentTime / player.duration, 0), 1)
    }
}

extension View {
    /// Закрепляет мини-плеер над нижней границей экрана (панелью вкладок).
    func withMiniPlayer() -> some View {
        safeAreaInset(edge: .bottom) { MiniPlayerBar() }
    }
}
