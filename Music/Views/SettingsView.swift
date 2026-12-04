//
//  SettingsView.swift
//  Music
//
//  Шаг 5: настройки (шестерёнка в табе «Медиатека»).
//  Spotify: профиль, тип подписки, выход из аккаунта.
//  ИИ-диджей: провайдер, API-ключ, base URL, модель, кнопка «Проверить».
//  Ключи хранятся только в Keychain устройства.
//

import SwiftUI

struct SettingsView: View {
    @ObservedObject private var auth = AppServices.shared.authService
    private let ai = AppServices.shared.aiService
    @Environment(\.dismiss) private var dismiss

    // MARK: Состояние формы ИИ

    @State private var provider: AIProvider = .gemini
    @State private var apiKey = ""
    @State private var baseURL = ""
    @State private var modelName = ""
    @State private var isTesting = false
    @State private var testResult: TestResult?
    @State private var isSaved = false
    @State private var errorMessage: String?
    @State private var isLogoutConfirmationShown = false

    private enum TestResult {
        case success(String)
        case failure(String)
    }

    var body: some View {
        NavigationStack {
            Form {
                spotifySection
                aiSection
                infoSection
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .onAppear(perform: fillFromStoredConfiguration)
            .confirmationDialog(
                "Выйти из Spotify?",
                isPresented: $isLogoutConfirmationShown,
                titleVisibility: .visible
            ) {
                Button("Выйти", role: .destructive) {
                    auth.logout()
                    dismiss()
                }
            } message: {
                Text("Токены удалятся из Keychain. Client ID и настройки ИИ останутся.")
            }
            .errorAlert($errorMessage)
        }
    }

    // MARK: Spotify

    private var spotifySection: some View {
        Section("Spotify") {
            if let profile = auth.userProfile {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.displayName ?? profile.id)
                            .font(.body.weight(.semibold))
                        Text(profile.email ?? profile.id)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                HStack {
                    Text("Подписка")
                    Spacer()
                    Text(profile.hasPremium ? "Premium" : "Бесплатный")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(profile.hasPremium ? Theme.accent : Color.secondary)
                }
            } else {
                Label("Профиль ещё не загружен", systemImage: "person.crop.circle")
                    .foregroundStyle(.secondary)
            }

            Button {
                isLogoutConfirmationShown = true
            } label: {
                Label("Выйти из аккаунта", systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
    }

    // MARK: ИИ-диджей

    private var aiSection: some View {
        Section {
            // Кастомный binding: поля URL/модель подставляются по умолчанию
            // только при явной смене провайдера пользователем.
            Picker("Провайдер", selection: providerBinding) {
                ForEach(AIProvider.allCases) { provider in
                    Text(provider.displayName).tag(provider)
                }
            }

            SecureField(provider.apiKeyPlaceholder, text: $apiKey)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            TextField("Base URL: \(provider.defaultBaseURL)", text: $baseURL)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            TextField("Модель: \(provider.defaultModel)", text: $modelName)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            HStack(spacing: 12) {
                Button {
                    saveConfiguration()
                } label: {
                    Label("Сохранить", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    runTest()
                } label: {
                    HStack(spacing: 6) {
                        if isTesting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "bolt.horizontal.fill")
                        }
                        Text("Проверить")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isTesting || apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if let testResult {
                switch testResult {
                case .success(let text):
                    Label(text, systemImage: "checkmark.seal.fill")
                        .font(.footnote)
                        .foregroundStyle(Theme.accent)
                case .failure(let text):
                    Label(text, systemImage: "xmark.octagon.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if isSaved {
                Label("Настройки сохранены", systemImage: "checkmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("ИИ-Диджей")
        } footer: {
            Text("Gemini: бесплатный ключ выдаётся в Google AI Studio (aistudio.google.com/apikey). «OpenAI-совместимый»: OpenAI, DeepSeek, OpenRouter или локальный Ollama. Base URL и модель можно оставить по умолчанию. Ключ хранится только в Keychain этого устройства.")
        }
    }

    private var providerBinding: Binding<AIProvider> {
        Binding(
            get: { provider },
            set: { newProvider in
                guard newProvider != provider else { return }
                provider = newProvider
                baseURL = newProvider.defaultBaseURL
                modelName = newProvider.defaultModel
                testResult = nil
                isSaved = false
            }
        )
    }

    // MARK: О приложении

    private var infoSection: some View {
        Section("О приложении") {
            HStack {
                Text("Версия")
                Spacer()
                Text(appVersion)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Плеер — это пульт Spotify Connect: звук играет в приложении Spotify, здесь только управление.")
                Text("Управление воспроизведением требует Spotify Premium. Медиатека, плейлисты и подборы ИИ доступны на любом аккаунте.")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    // MARK: Действия

    private func fillFromStoredConfiguration() {
        if let stored = ai.loadConfiguration() {
            provider = stored.provider
            apiKey = stored.apiKey
            baseURL = stored.baseURL
            modelName = stored.model
        } else {
            baseURL = provider.defaultBaseURL
            modelName = provider.defaultModel
        }
    }

    private var composedConfiguration: AIConfiguration {
        AIConfiguration(
            provider: provider,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private func saveConfiguration() {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "Укажи API-ключ провайдера."
            return
        }
        ai.saveConfiguration(composedConfiguration)
        isSaved = true
    }

    private func runTest() {
        Task { @MainActor in
            isTesting = true
            isSaved = false
            defer { isTesting = false }
            do {
                try await ai.testConfiguration(composedConfiguration)
                let model = modelName.trimmingCharacters(in: .whitespaces)
                testResult = .success("Ключ работает, модель \(model.isEmpty ? provider.defaultModel : model) отвечает.")
            } catch {
                testResult = .failure(error.userMessage)
            }
        }
    }
}
