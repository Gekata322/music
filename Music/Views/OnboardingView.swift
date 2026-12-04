//
//  OnboardingView.swift
//  Music
//
//  Первый запуск: короткое знакомство с приложением и (необязательно)
//  настройка ИИ-провайдера. Никаких аккаунтов — музыка играет локально.
//

import SwiftUI

struct OnboardingView: View {
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

    private let ai = AppServices.shared.aiService

    @State private var provider: AIProvider = .gemini
    @State private var apiKey = ""
    @State private var isSaved = false
    @State private var testResult: TestResult?
    @State private var isTesting = false
    @State private var errorMessage: String?

    private enum TestResult {
        case success(String)
        case failure(String)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                hero
                featureList
                aiSetupCard

                Button {
                    hasCompletedOnboarding = true
                } label: {
                    Text("Начать")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
        }
        .onAppear(perform: fillFromStoredConfiguration)
        .errorAlert($errorMessage)
    }

    // MARK: Экраны

    private var hero: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 52, weight: .bold))
                .foregroundStyle(Theme.accent)

            Text("Автономный ИИ-плеер")
                .font(.largeTitle.bold())

            Text("Музыка YouTube прямо в приложении: поиск, очереди, фоновое воспроизведение и ИИ-диджей. Без подписок и внешних сервисов.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 20)
    }

    private var featureList: some View {
        VStack(alignment: .leading, spacing: 12) {
            featureRow("speaker.wave.2.fill",
                       "Звук играет в приложении",
                       "Экран блокировки, наушники и Bluetooth работают нативно.")
            featureRow("square.stack.3d.up.fill",
                       "Медиатека на устройстве",
                       "Избранное, история и плейлисты хранятся локально; плейлисты YouTube импортируются по ссылке.")
            featureRow("sparkles",
                       "ИИ-диджей",
                       "Микс из твоих треков или новый плейлист по обычному текстовому запросу.")
        }
    }

    private func featureRow(_ icon: String, _ title: String, _ message: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(Theme.accent)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    private var aiSetupCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ИИ-диджей (необязательно)")
                .font(.subheadline.weight(.semibold))

            Picker("Провайдер", selection: $provider) {
                ForEach(AIProvider.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.segmented)

            SecureField(provider.apiKeyPlaceholder, text: $apiKey)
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
                Label("Настройки ИИ сохранены", systemImage: "checkmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Text("Gemini: бесплатный ключ выдаётся в Google AI Studio (aistudio.google.com/apikey). «OpenAI-совместимый»: OpenAI, DeepSeek, OpenRouter или локальный Ollama. Этот шаг можно пропустить и настроить позже в Настройках.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: Действия

    private func fillFromStoredConfiguration() {
        if let stored = ai.loadConfiguration() {
            provider = stored.provider
            apiKey = stored.apiKey
        }
    }

    private var composedConfiguration: AIConfiguration {
        AIConfiguration(provider: provider, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func saveConfiguration() {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Укажи API-ключ провайдера (или пропусти этот шаг)."
            return
        }
        ai.saveConfiguration(composedConfiguration)
        isSaved = true
        testResult = nil
    }

    private func runTest() {
        Task { @MainActor in
            isTesting = true
            defer { isTesting = false }
            do {
                try await ai.testConfiguration(composedConfiguration)
                testResult = .success("Ключ работает.")
            } catch {
                testResult = .failure(error.userMessage)
            }
        }
    }
}
