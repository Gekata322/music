//
//  ListeningStatsService.swift
//  Music
//
//  Статистика прослушивания: считается на устройстве и хранится в JSON-файле
//  в каталоге Application Support. Собирает:
//    - включения треков (playCount) — «включением» считается первое реальное
//      звучание трека после его запуска (не попытка загрузки, не пауза);
//    - суммарное время реального звучания каждого трека (секунды);
//    - дневные итоги (для графика «за неделю» на экране статистики);
//    - общие счётчики: все включения, всё время, уникальные треки.
//  Данные никуда не отправляются — только локальный файл на устройстве.
//

import Foundation
import UIKit

/// Статистика одного трека.
struct TrackStats: Codable, Identifiable {
    let videoId: String
    var title: String
    var artist: String
    var thumbnailURL: String?
    /// Сколько раз трек включался.
    var playCount: Int
    /// Суммарные секунды реального звучания (паузы и буферизация не считаются).
    var secondsListened: TimeInterval
    /// Когда трек играли в последний раз (для обрезки старых записей).
    var lastPlayedAt: Date

    var id: String { videoId }
}

/// Итоги одного дня. Ключ в словаре — «yyyy-MM-dd».
struct DailyStats: Codable {
    var plays: Int = 0
    var secondsListened: TimeInterval = 0
}

/// Снимок всей статистики — ровно он живёт в JSON-файле на диске.
struct ListeningStatsSnapshot: Codable {
    var tracks: [String: TrackStats] = [:]
    var daily: [String: DailyStats] = [:]
    var totalPlays: Int = 0
    var totalSeconds: TimeInterval = 0
    var firstRecordedAt: Date = Date()
}

@MainActor
final class ListeningStatsService: ObservableObject {

    @Published private(set) var snapshot = ListeningStatsSnapshot()

    /// Верхняя граница треков в статистике: 500 записей с запасом —
    /// файл остаётся лёгким даже после месяцев прослушивания.
    private static let maxTracks = 500
    /// Дневные итоги держим за последние 60 дней.
    private static let maxDays = 60

    private let fileURL: URL
    private var saveTask: Task<Void, Never>?
    private var backgroundObserver: NSObjectProtocol?

    init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory,
                                                 in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("listening_stats.json")

        loadFromDisk()

        // Приложение уходит с переднего плана — сразу сбрасываем накопленное
        // на диск: в фоне iOS может не дать записать файл.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.flushToDisk() }
        }
    }

    deinit {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
    }

    // MARK: Запись (вызывает AudioPlayerService)

    /// Трек реально зазвучал: плеер перешёл в playing, а не просто начал
    /// грузиться. Вызывается один раз на запуск трека.
    func recordPlay(_ track: Track) {
        var entry = snapshot.tracks[track.videoId] ?? TrackStats(
            videoId: track.videoId,
            title: track.title,
            artist: track.artist,
            thumbnailURL: track.thumbnailURL,
            playCount: 0,
            secondsListened: 0,
            lastPlayedAt: Date()
        )
        entry.title = track.title
        entry.artist = track.artist
        entry.thumbnailURL = track.thumbnailURL
        entry.playCount += 1
        entry.lastPlayedAt = Date()
        snapshot.tracks[track.videoId] = entry

        snapshot.totalPlays += 1
        bumpDaily { $0.plays += 1 }
        trimIfNeeded()
        scheduleSave()
    }

    /// Добавляет секунды реального звучания (тик 0.5 с от периодического
    /// наблюдателя AVPlayer). Значения больше 2 с отбрасываются — защита
    /// от скачков времени при смене трека или перемотке.
    func addListenTime(_ seconds: TimeInterval, for track: Track) {
        guard seconds > 0, seconds <= 2 else { return }
        var entry = snapshot.tracks[track.videoId] ?? TrackStats(
            videoId: track.videoId,
            title: track.title,
            artist: track.artist,
            thumbnailURL: track.thumbnailURL,
            playCount: 0,
            secondsListened: 0,
            lastPlayedAt: Date()
        )
        entry.secondsListened += seconds
        entry.lastPlayedAt = Date()
        snapshot.tracks[track.videoId] = entry

        snapshot.totalSeconds += seconds
        bumpDaily { $0.secondsListened += seconds }
        scheduleSave()
    }

    /// Полный сброс статистики.
    func reset() {
        snapshot = ListeningStatsSnapshot(firstRecordedAt: Date())
        flushToDisk()
    }

    // MARK: Данные для UI

    /// Уникальных треков в статистике.
    var uniqueTrackCount: Int { snapshot.tracks.count }

    /// Топ-10 треков: сначала по числу включений, при равенстве — по времени звучания.
    var topTracks: [TrackStats] {
        snapshot.tracks.values
            .sorted { lhs, rhs in
                if lhs.playCount != rhs.playCount { return lhs.playCount > rhs.playCount }
                return lhs.secondsListened > rhs.secondsListened
            }
            .prefix(10)
            .map { $0 }
    }

    /// Секунды звучания за последние `days` дней (сегодня включительно).
    func secondsInLastDays(_ days: Int) -> TimeInterval {
        dailyUsage(days: days).reduce(0) { $0 + $1.seconds }
    }

    /// Звучание по дням, старые в начале: (метка «Сег»/«5.12», секунды).
    func dailyUsage(days: Int) -> [(label: String, seconds: TimeInterval)] {
        let calendar = Calendar.current
        var result: [(label: String, seconds: TimeInterval)] = []
        for offset in (-days + 1)...0 {
            let date = calendar.date(byAdding: .day, value: offset, to: Date()) ?? Date()
            let key = Self.dayKeyFormatter.string(from: date)
            let label = offset == 0 ? "Сег" : Self.dayLabelFormatter.string(from: date)
            result.append((label: label, seconds: snapshot.daily[key]?.secondsListened ?? 0))
        }
        return result
    }

    // MARK: Приватное

    private func bumpDaily(_ mutation: (inout DailyStats) -> Void) {
        let key = Self.dayKeyFormatter.string(from: Date())
        var day = snapshot.daily[key] ?? DailyStats()
        mutation(&day)
        snapshot.daily[key] = day
    }

    /// Не даём статистике расти бесконечно: топ треков по свежести и 60 дней итогов.
    private func trimIfNeeded() {
        if snapshot.tracks.count > Self.maxTracks {
            let keep = Set(snapshot.tracks.values
                .sorted { $0.lastPlayedAt > $1.lastPlayedAt }
                .prefix(Self.maxTracks)
                .map(\.videoId))
            snapshot.tracks = snapshot.tracks.filter { keep.contains($0.key) }
        }
        if snapshot.daily.count > Self.maxDays {
            let keep = Set(snapshot.daily.keys.sorted().suffix(Self.maxDays))
            snapshot.daily = snapshot.daily.filter { keep.contains($0.key) }
        }
    }

    /// Сохраняем на диск не чаще раза в 3 секунды: тики времени идут каждые 0.5 с.
    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.saveTask = nil
            self.flushToDisk()
        }
    }

    /// Немедленная запись на диск (уход в фон, сброс статистики).
    func flushToDisk() {
        saveTask?.cancel()
        saveTask = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let loaded = try? decoder.decode(ListeningStatsSnapshot.self, from: data) {
            snapshot = loaded
        }
    }

    private static let dayKeyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let dayLabelFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d.M"
        return formatter
    }()
}

extension TimeInterval {
    /// «5 мин», «3 ч 24 мин», «12 ч» — для карточек статистики.
    var listeningDurationString: String {
        let total = Int(self)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0, minutes > 0 { return "\(hours) ч \(minutes) мин" }
        if hours > 0 { return "\(hours) ч" }
        if minutes > 0 { return "\(minutes) мин" }
        return total > 0 ? "меньше минуты" : "0 мин"
    }
}
