//
//  StatsView.swift
//  Music
//
//  Экран статистики прослушивания: итоговые карточки (время, включения,
//  уникальные треки), график за неделю и топ-10 треков. Данные берёт из
//  ListeningStatsService — всё считается локально на устройстве.
//

import SwiftUI

struct StatsView: View {
    @ObservedObject private var stats = AppServices.shared.stats
    @State private var isConfirmingReset = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summaryCards
                weekSection
                topTracksSection
                if stats.snapshot.totalPlays > 0 {
                    resetButton
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Статистика")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Сбросить статистику?", isPresented: $isConfirmingReset) {
            Button("Сбросить", role: .destructive) { stats.reset() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Включения, время и топ треков будут удалены безвозвратно.")
        }
    }

    // MARK: Итоговые карточки

    private var summaryCards: some View {
        HStack(spacing: 10) {
            summaryCard(title: "Время",
                        value: stats.snapshot.totalSeconds.listeningDurationString,
                        icon: "clock.fill")
            summaryCard(title: "Включений",
                        value: "\(stats.snapshot.totalPlays)",
                        icon: "play.fill")
            summaryCard(title: "Треков",
                        value: "\(stats.uniqueTrackCount)",
                        icon: "music.note.list")
        }
    }

    private func summaryCard(title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(Theme.accent)
            Text(value)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Неделя

    private var weekSection: some View {
        let usage = stats.dailyUsage(days: 7)
        // Минимум масштаба 60 с — чтобы один короткий трек давал заметный столбик.
        let maxSeconds = max(usage.map(\.seconds).max() ?? 0, 60)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Прослушано за неделю")
                    .font(.headline)
                Spacer()
                Text(stats.secondsInLastDays(7).listeningDurationString)
                    .font(.subheadline)
                    .foregroundStyle(Theme.accent)
            }

            HStack(alignment: .bottom, spacing: 8) {
                ForEach(Array(usage.enumerated()), id: \.offset) { _, day in
                    VStack(spacing: 4) {
                        Capsule()
                            .fill(day.seconds > 0 ? Theme.accent : Color(.systemGray5))
                            .frame(height: max(4, 72 * day.seconds / maxSeconds))
                        Text(day.label)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Топ треков

    private var topTracksSection: some View {
        Group {
            if stats.topTracks.isEmpty {
                emptyState
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Топ-10 треков")
                        .font(.headline)

                    VStack(spacing: 0) {
                        ForEach(Array(stats.topTracks.enumerated()), id: \.element.id) { index, item in
                            topTrackRow(index: index + 1, item: item)
                            if index < stats.topTracks.count - 1 {
                                Divider()
                            }
                        }
                    }
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func topTrackRow(index: Int, item: TrackStats) -> some View {
        HStack(spacing: 12) {
            Text("\(index)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20)

            // Компактная обложка: топ-10 не должен тянуть мегабайты maxres.
            TrackCover(url: item.thumbnailURL.flatMap(Track.smallThumbnailURL(fromString:)),
                       size: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.body)
                    .lineLimit(1)
                Text(item.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Label("\(item.playCount)", systemImage: "play.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                Text(item.secondsListened.listeningDurationString)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Пока пусто")
                .font(.headline)
            Text("Включи пару треков — здесь появится время прослушивания и любимые треки.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Сброс

    private var resetButton: some View {
        Button(role: .destructive) {
            isConfirmingReset = true
        } label: {
            Label("Сбросить статистику", systemImage: "trash.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }
}
