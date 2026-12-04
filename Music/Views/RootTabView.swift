//
//  RootTabView.swift
//  Music
//
//  Три вкладки: Поиск, Медиатека, ИИ-Диджей.
//  Мини-плеер закреплён над панелью вкладок в каждом разделе.
//

import SwiftUI

struct RootTabView: View {
    var body: some View {
        TabView {
            SearchView()
                .tabItem { Label("Поиск", systemImage: "magnifyingglass") }

            LibraryView()
                .tabItem { Label("Медиатека", systemImage: "music.note.list") }

            AIDJView()
                .tabItem { Label("ИИ-Диджей", systemImage: "sparkles") }
        }
    }
}
