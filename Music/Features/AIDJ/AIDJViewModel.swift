//
//  AIDJViewModel.swift
//  Music
//
//  ViewModel таба «ИИ-Диджей». Два режима:
//    - из медиатеки: ИИ выбирает треки из избранного и истории пользователя;
//    - генерация: ИИ возвращает список «исполнитель — трек», приложение
//      само находит каждый трек поиском YouTube и запускает очередь.
//

import Foundation

@MainActor
final class AIDJViewModel: ObservableObject {

    enum Mode: String, CaseIterable, Identifiable {
        case fromLibrary
        case generated

        var id: String { rawValue }

        var title: String {
            switch self {
            case .fromLibrary: return "Из медиатеки"
            case .generated: return "Сгенерировать"
            }
        }
    }

    enum Phase: Equatable {
        case idle
        case thinking      // ИИ обдумывает подбор
        case searching     // ищем треки в YouTube (режим генерации)
        case ready
    }

    // MARK: Состояние для UI

    @Published var mode: Mode = .fromLibrary
    @Published var requestText = ""
    @Published var trackCount: Double = 12

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var statusLine = ""
    @Published private(set) var resultTracks: [Track] = []
    @Published private(set) var resultComment = ""
    @Published private(set) var resultProvider = ""
    @Published private(set) var requestedCount = 0
    @Published private(set) var missedCount = 0

    @Published var errorMessage: String?
    @Published var infoMessage: String?

    /// Готовые подсказки-чипсы под полем запроса.
    static let suggestions = [
        "Энергичная тренировка",
        "Спокойный вечер с книгой",
        "Дождь за окном и кофе",
        "Дорога на работу",
        "Что-то редкое и новое",
        "Музыка для концентрации"
    ]

    private let ai = AppServices.shared.aiService
    private let youTube = AppServices.shared.youTube
    private let library = AppServices.shared.library
    private let player = AppServices.shared.player

    var isBusy: Bool { phase == .thinking || phase == .searching }

    // MARK: Запуск

    func run() {
        guard !isBusy else { return }
        switch mode {
        case .fromLibrary:
            runLibraryMix()
        case .generated:
            runGeneratedPlaylist()
        }
    }

    // MARK: Режим «Из медиатеки»

    private func runLibraryMix() {
        let candidates = mergedLibraryCandidates()
        guard candidates.count >= 5 else {
            errorMessage = "В медиатеке слишком мало треков. Добавь избранное (звёздочка) или послушай что-нибудь — и попробуй снова."
            return
        }
        let limit = Int(trackCount)
        Task { @MainActor in
            phase = .thinking
            statusLine = "ИИ выбирает треки из \(candidates.count) твоих…"
            do {
                let result = try await ai.selectTracksFromLibrary(candidates,
                                                                  userRequest: requestText,
                                                                  limit: limit)
                var byId: [String: Track] = [:]
                for track in candidates {
                    byId[track.videoId] = track
                }
                resultTracks = result.trackIDs.compactMap { byId[$0] }
                resultComment = result.comment
                resultProvider = "\(result.provider.displayName) · \(result.model)"
                requestedCount = resultTracks.count
                missedCount = result.ignoredSuggestions
                phase = .ready
            } catch {
                errorMessage = error.userMessage
                phase = .idle
            }
        }
    }

    /// Избранное + история без дубликатов (для промпта ИИ).
    private func mergedLibraryCandidates() -> [Track] {
        var seen = Set<String>()
        var merged: [Track] = []
        for track in library.favorites + library.history {
            if seen.insert(track.videoId).inserted {
                merged.append(track)
            }
        }
        return Array(merged.prefix(400))
    }

    // MARK: Режим «Сгенерировать»

    private func runGeneratedPlaylist() {
        let count = Int(trackCount)
        Task { @MainActor in
            phase = .thinking
            statusLine = "ИИ придумывает плейлист…"
            do {
                let generated = try await ai.generatePlaylist(userRequest: requestText, trackCount: count)
                phase = .searching

                var found: [Track] = []
                var missed = 0
                let total = generated.tracks.count
                for (index, suggestion) in generated.tracks.enumerated() {
                    statusLine = "Ищем \(index + 1)/\(total): \(suggestion.artist) — \(suggestion.title)"
                    do {
                        let query = [suggestion.artist, suggestion.title]
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                        let results = try await youTube.search(query)
                        if let best = Self.bestMatch(for: suggestion, in: results) {
                            found.append(best)
                        } else {
                            missed += 1
                        }
                    } catch {
                        missed += 1
                    }
                }

                resultTracks = found
                resultComment = generated.comment
                resultProvider = "\(generated.provider.displayName) · \(generated.model)"
                requestedCount = total
                missedCount = missed

                guard !found.isEmpty else {
                    phase = .idle
                    errorMessage = "Ни один трек не нашёлся в YouTube. Попробуй переформулировать запрос или проверь зеркала в Настройках."
                    return
                }

                // Требование режима: сразу запускаем очередь воспроизведения.
                player.play(tracks: found, startingAt: 0)
                phase = .ready
            } catch {
                errorMessage = error.userMessage
                phase = .idle
            }
        }
    }

    // MARK: Подбор лучшего совпадения

    /// Из выдачи поиска выбираем трек, точнее всего совпадающий с идеей ИИ:
    /// первым результатом часто оказывается кавер, ремикс или «live»-версия.
    private static func bestMatch(for suggestion: AITrackSuggestion, in results: [Track]) -> Track? {
        guard let first = results.first else { return nil }
        let targetTitle = Self.normalized(suggestion.title)
        guard !targetTitle.isEmpty else { return first }
        let targetArtist = Self.normalized(suggestion.artist)

        var best = first
        var bestScore = Int.min
        for track in results {
            let title = Self.normalized(track.title)
            guard !title.isEmpty else { continue }

            var score = 0
            if title == targetTitle {
                score += 10
            } else if title.contains(targetTitle) || targetTitle.contains(title) {
                score += 6
            }

            let artist = Self.normalized(track.artist)
            if !targetArtist.isEmpty,
               artist.contains(targetArtist) || targetArtist.contains(artist) {
                score += 4
            }

            // Штрафуем версии, которые почти наверняка не то, что просил ИИ.
            for marker in ["live", "cover", "karaoke", "remix", "instrumental", "nightcore", "8d"] where title.contains(marker) {
                score -= 4
            }

            if score > bestScore {
                bestScore = score
                best = track
            }
        }
        return best
    }

    /// Нормализация строки: нижний регистр, без диакритики и пунктуации —
    /// чтобы «Странный × Случай» и «странный случай» сравнивались одинаково.
    private static func normalized(_ value: String) -> String {
        value.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    // MARK: Действия с результатом

    func playResult() {
        guard phase == .ready, !resultTracks.isEmpty else { return }
        player.play(tracks: resultTracks, startingAt: 0)
        infoMessage = "Микс ИИ запущен."
    }

    func saveResultToPlaylist() {
        guard phase == .ready, !resultTracks.isEmpty else { return }
        let trimmed = requestText.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty
            ? "Микс ИИ"
            : "ИИ — \(String(trimmed.prefix(40)))"
        library.createPlaylist(name: name, tracks: resultTracks)
        infoMessage = "Плейлист «\(name)» сохранён в медиатеке."
    }
}
