//
//  AppRootView.swift
//  Music
//
//  Корневой экран: восстанавливает сессию Spotify при запуске и решает,
//  что показать — онбординг (вход) или три вкладки приложения.
//

import SwiftUI

@MainActor
final class SessionModel: ObservableObject {
    @Published private(set) var isRestoring = true

    func restoreSession() async {
        await AppServices.shared.authService.restoreSessionIfNeeded()
        isRestoring = false
    }
}

struct AppRootView: View {
    @StateObject private var model = SessionModel()
    @ObservedObject private var auth = AppServices.shared.authService

    var body: some View {
        Group {
            if model.isRestoring {
                splash
            } else if auth.isAuthenticated {
                RootTabView()
            } else {
                OnboardingView()
            }
        }
        .task { await model.restoreSession() }
    }

    private var splash: some View {
        VStack(spacing: 12) {
            Image(systemName: "music.note")
                .font(.system(size: 48))
                .foregroundStyle(Theme.accent)
            ProgressView()
            Text("Восстанавливаем сессию…")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
