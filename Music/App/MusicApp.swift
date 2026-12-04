//
//  MusicApp.swift
//  Music
//
//  Точка входа приложения. Тёмная тема включена глобально,
//  зелёный акцент — общий цвет всех экранов.
//
//  ВАЖНО: если в локальном проекте остались шаблонные MusicApp.swift и
//  ContentView.swift от Xcode — УДАЛИ их (@main должен быть один) и добавь
//  файлы из папок Music/App, Music/Views, Music/Features в таргет.
//

import SwiftUI

@main
struct MusicApp: App {
    var body: some Scene {
        WindowGroup {
            AppRootView()
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}
