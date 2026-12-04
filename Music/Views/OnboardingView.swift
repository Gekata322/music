//
//  OnboardingView.swift
//  Music
//
//  Первый запуск: ввод Spotify Client ID и вход через OAuth 2.0 + PKCE.
//  Показывается, пока нет активной сессии.
//

import SwiftUI

struct OnboardingView: View {
    @ObservedObject private var auth = AppServices.shared.authService

    @State private var clientID = ""
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            VStack(spacing: 12) {
                Image(systemName: "music.note")
                    .font(.system(size: 52, weight: .bold))
                    .foregroundStyle(Theme.accent)

                Text("Музыка с ИИ-диджеем")
                    .font(.largeTitle.bold())

                Text("Твоя медиатека Spotify и подбор треков нейросетью по обычному текстовому запросу.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Spotify Client ID")
                    .font(.subheadline.weight(.semibold))

                TextField("Вставь Client ID из Spotify Dashboard", text: $clientID)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)

                Text("Получить: developer.spotify.com/dashboard → твоё приложение → Settings → Client ID. Redirect URI приложения должен быть: musicplayer://callback")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                login()
            } label: {
                Group {
                    if isWorking {
                        ProgressView().tint(.white)
                    } else {
                        Text("Войти через Spotify")
                            .font(.headline)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isWorking)

            Spacer()

            Text("Управление воспроизведением требует Spotify Premium. Медиатека и плейлисты доступны и на бесплатном аккаунте.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .onAppear { prefillClientID() }
        .errorAlert($errorMessage)
    }

    private func prefillClientID() {
        if clientID.isEmpty {
            clientID = auth.storedClientID ?? ""
        }
    }

    private func login() {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Укажи Spotify Client ID — получить его можно на developer.spotify.com/dashboard."
            return
        }

        Task { @MainActor in
            isWorking = true
            defer { isWorking = false }
            auth.saveClientID(trimmed)
            do {
                try await auth.authenticate()
                // Успех: isAuthenticated станет true, AppRootView сам переключит экран
            } catch {
                errorMessage = error.userMessage
            }
        }
    }
}
