//
//  Components.swift
//  Music
//
//  Общие элементы интерфейса: тема, обложка, строка трека,
//  пустые состояния, алерты.
//

import SwiftUI
import UIKit

// MARK: - Тема

enum Theme {
    /// Красный акцент в духе YouTube.
    static let accent = Color(red: 0.968, green: 0.227, blue: 0.227)
}

// MARK: - Обложка

/// Квадратная обложка с плейсхолдером, пока картинка не загрузилась.
/// С флагом highRes сначала пробуем максимальное разрешение
/// (maxresdefault 1280×720 / SoundCloud t500x500), при неудаче — исходную
/// ссылку: обложка перестаёт «мылиться» в полноэкранном плеере.
struct TrackCover: View {
    let url: URL?
    var size: CGFloat = 48
    var highRes = false

    var body: some View {
        Group {
            if highRes, let primary = highResCandidate {
                HighResCover(primary: primary, fallback: url, size: size)
            } else {
                remoteImage(url)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size >= 100 ? 12 : 8))
    }

    /// Ссылка на обложку в максимальном разрешении (если удалось построить).
    private var highResCandidate: URL? {
        guard let urlString = url?.absoluteString else { return nil }
        return Track.highResThumbnailURL(fromString: urlString)
    }

    @ViewBuilder
    private func remoteImage(_ url: URL?) -> some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            default:
                placeholder
            }
        }
    }

    private var placeholder: some View {
        ZStack {
            Rectangle().fill(Color.white.opacity(0.08))
            Image(systemName: "music.note")
                .font(.system(size: size * 0.35))
                .foregroundStyle(.secondary)
        }
    }
}

/// Обложка с каскадом источников: primary (maxres) → fallback (исходная).
/// YouTube на несуществующее maxres отдаёт серую заглушку 120×90 со статусом
/// 200, поэтому проверяем ширину картинки: маленькая — берём fallback.
private struct HighResCover: View {
    let primary: URL
    let fallback: URL?
    let size: CGFloat

    @State private var image: UIImage?

    var body: some View {
        // Важно: if/else внутри Group — модификатор .task обязан висеть
        // на конкретном view, иначе компилятор видит «Any has no member».
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Rectangle().fill(Color.white.opacity(0.08))
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.35))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: primary) {
            image = await Self.loadBestImage(primary: primary, fallback: fallback)
        }
    }

    private static func loadBestImage(primary: URL, fallback: URL?) async -> UIImage? {
        if let (data, _) = try? await URLSession.shared.data(from: primary),
           let loaded = UIImage(data: data),
           loaded.size.width >= 200 {
            return loaded
        }
        if let fallback,
           let (data, _) = try? await URLSession.shared.data(from: fallback),
           let loaded = UIImage(data: data) {
            return loaded
        }
        return nil
    }
}

// MARK: - Строка трека

struct TrackRow: View {
    var index: Int?
    let track: Track
    var subtitle: String? = nil
    /// Подсвечивает строку играющего трека.
    var isCurrent = false
    /// Показывает звёздочку «в избранном».
    var showsFavoriteBadge = false

    var body: some View {
        HStack(spacing: 12) {
            if let index {
                Text("\(index)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
            }

            // Компактная обложка для списков (mqdefault / t200x200): быстрый
            // скролл и в разы меньше трафика, чем maxres на каждую строку.
            TrackCover(url: track.smallThumbnailURL)

            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.body)
                    .lineLimit(2)
                    .foregroundStyle(isCurrent ? Theme.accent : Color.primary)
                Text(subtitle ?? track.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            if showsFavoriteBadge {
                Image(systemName: "star.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Пустое состояние

/// Заглушка для пустых списков.
struct EmptyStateView: View {
    var systemImage = "tray"
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Алерты

struct MessageAlertModifier: ViewModifier {
    let title: String
    @Binding var message: String?

    func body(content: Content) -> some View {
        content.alert(
            title,
            isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }
}

extension View {
    /// Алерт с сообщением об ошибке (nil — скрыт).
    func errorAlert(_ message: Binding<String?>) -> some View {
        modifier(MessageAlertModifier(title: "Ошибка", message: message))
    }

    /// Алерт с информационным сообщением (nil — скрыт).
    func infoAlert(_ message: Binding<String?>) -> some View {
        modifier(MessageAlertModifier(title: "Готово", message: message))
    }
}

// MARK: - Ошибки

extension Error {
    /// Человеческий текст ошибки: у LocalizedError берём errorDescription.
    var userMessage: String {
        if let localized = self as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return localizedDescription
    }
}
