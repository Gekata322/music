//
//  RootTabView.swift
//  Music
//
//  Три вкладки приложения: Плеер, ИИ-Диджей, Медиатека и Настройки.
//

import SwiftUI

struct RootTabView: View {
    var body: some View {
        TabView {
            PlayerView()
                .tabItem { Label("Плеер", systemImage: "play.circle.fill") }

            AIDJView()
                .tabItem { Label("ИИ-Диджей", systemImage: "sparkles") }

            LibraryAndSettingsView()
                .tabItem { Label("Медиатека", systemImage: "music.note.list") }
        }
    }
}
