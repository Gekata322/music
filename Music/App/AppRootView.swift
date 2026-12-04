//
//  AppRootView.swift
//  Music
//
//  Корневой экран: при первом запуске показывает онбординг,
//  затем — три вкладки приложения.
//

import SwiftUI

struct AppRootView: View {
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

    var body: some View {
        if hasCompletedOnboarding {
            RootTabView()
        } else {
            OnboardingView()
        }
    }
}
