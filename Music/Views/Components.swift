//
//  Components.swift
//  Music
//
//  Общие элементы интерфейса: тема, обложка, строка трека, алерты.
//

import SwiftUI

// MARK: - Тема

enum Theme {
    /// Зелёный акцент в духе Spotify.
    static let accent = Color(red: 0.114, green: 0.749, blue: 0.329)
}

// MARK: - Обложка

/// Квадратная обложка с плейсхолдером, пока картинка не загрузилась.
struct TrackCover: View {
    let url: URL?
    var size: CGFloat = 48

    var body: some View {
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
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size >= 100 ? 12 : 8))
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

// MARK: - Строка трека

struct TrackRow: View {
    var index: Int?
    let track: SpotifyTrack
    var subtitle: String?

    init(index: Int? = nil, track: SpotifyTrack, subtitle: String? = nil) {
        self.index = index
        self.track = track
        self.subtitle = subtitle
    }

    var body: some View {
        HStack(spacing: 12) {
            if let index {
                Text("\(index)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
            }

            TrackCover(url: track.coverURL)

            VStack(alignment: .leading, spacing: 3) {
                Text(track.name)
                    .font(.body)
                    .lineLimit(1)
                Text(subtitle ?? track.artistNames)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Пустое состояние

/// Заглушка для пустых списков (аналог ContentUnavailableView для iOS 16).
struct EmptyStateView: View {
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "tray")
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
