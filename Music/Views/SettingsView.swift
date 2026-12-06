//
//  SettingsView.swift
//  Music
//
//  Настройки: сервер аудио (Backend URL), источники музыки (зеркала
//  Piped/Invidious, ключ YouTube Data API), ИИ-диджей (провайдер, ключ,
//  модель), оффлайн-кэш аудио и статистика прослушивания. Ключи хранятся
//  локально.
//

import SwiftUI

struct SettingsView: View {
    private let youTube = AppServices.shared.youTube
    private let ai = AppServices.shared.aiService
    @Environment(\.dismiss) private var dismiss

    // MARK: Состояние источников

    @State private var backendURL = ""
    @State private var pipedMirrors: [String] = []
    @State private var invidiousMirrors: [String] = []
    @State private var youtubeAPIKey = ""
    @State private var sourcesSaved = false

    // MARK: Состояние формы ИИ

    @State private var provider: AIProvider = .gemini
    @State private var apiKey = ""
    @State private var baseURL = ""
    @State private var modelName = ""
    @State private var isTesting = false
    @State private var testResult: TestResult?
    @State private var aiSaved = false
    @State private var errorMessage: String?

    // MARK: Состояние оффлайн-кэша

    @State private var cacheSummary = ""
    @State private var isClearingCache = false

    private enum TestResult {
        case success(String)
        case failure(String)
    }

    var body: some View {
        NavigationStack {
            Form {
                backendSection
                sourcesSection
                pipedSection
                invidiousSection
                aiSection
                cacheSection
                statsSection
                infoSection
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .onAppear(perform: fillFromStoredValues)
            .errorAlert($errorMessage)
        }
    }

    // MARK: Сервер аудио

    private var backendSection: some View {
        Section {
            TextField("https://my-music-api.onrender.com", text: $backendURL)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            Button {
                saveSources()
            } label: {
                Label("Сохранить источники", systemImage: "checkmark.circle.fill")
            }

            if sourcesSaved {
                Label("Источники сохранены", systemImage: "checkmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Сервер аудио (Backend URL)")
        } footer: {
            Text("Адрес Python-сервера из папки backend/ репозитория, задеплоенного на Render.com или Koyeb (см. backend/README.md). Даёт мгновенный поиск и нативный звук через AVPlayer — без зеркал и WKWebView. Оставь пустым — будут работать зеркала ниже. Адрес хранится в UserDefaults и меняется без пересборки .ipa.")
        }
    }

    // MARK: Источники

    private var sourcesSection: some View {
        Section {
            TextField("YouTube Data API v3 — ключ (необязательно)", text: $youtubeAPIKey)
                .keyboardType(.asciiCapable)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        } header: {
            Text("Поиск и стриминг")
        } footer: {
            Text("Ключ YouTube Data API — резервный источник поиска и импорта плейлистов, если сервер аудио не задан (создаётся в Google Cloud Console → APIs & Services → Credentials). Аудиопотоки: сервер аудио, а без него — зеркала ниже.")
        }
    }

    private var pipedSection: some View {
        Section {
            ForEach(pipedMirrors.indices, id: \.self) { index in
                mirrorField($pipedMirrors[index])
            }
            .onDelete { pipedMirrors.remove(atOffsets: $0) }

            Button {
                pipedMirrors.append("")
            } label: {
                Label("Добавить зеркало Piped", systemImage: "plus")
            }

            Button(role: .destructive) {
                pipedMirrors = YouTubeMusicService.defaultPipedInstances
            } label: {
                Label("Сбросить к стандартным", systemImage: "arrow.uturn.backward")
            }
        } header: {
            Text("Зеркала Piped API (резерв)")
        } footer: {
            Text("Используются, если сервер аудио не задан или не ответил. Первое зеркало — основное, остальные резервные.")
        }
    }

    private var invidiousSection: some View {
        Section {
            ForEach(invidiousMirrors.indices, id: \.self) { index in
                mirrorField($invidiousMirrors[index])
            }
            .onDelete { invidiousMirrors.remove(atOffsets: $0) }

            Button {
                invidiousMirrors.append("")
            } label: {
                Label("Добавить зеркало Invidious", systemImage: "plus")
            }

            Button(role: .destructive) {
                invidiousMirrors = YouTubeMusicService.defaultInvidiousInstances
            } label: {
                Label("Сбросить к стандартным", systemImage: "arrow.uturn.backward")
            }
        } header: {
            Text("Зеркала Invidious API (резерв)")
        } footer: {
            Text("Последний рубеж: используются, если ни сервер, ни зеркала Piped не ответили.")
        }
    }

    private func mirrorField(_ binding: Binding<String>) -> some View {
        TextField("https://pipedapi.example.com", text: binding)
            .keyboardType(.URL)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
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
                .keyboardType(.URL)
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

            if aiSaved {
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
                aiSaved = false
            }
        )
    }

    // MARK: Оффлайн-кэш

    private var cacheSection: some View {
        Section {
            HStack {
                Text("Занято на устройстве")
                Spacer()
                Text(cacheSummary.isEmpty ? "—" : cacheSummary)
                    .foregroundStyle(.secondary)
            }

            Button(role: .destructive) {
                clearAudioCache()
            } label: {
                HStack(spacing: 6) {
                    if isClearingCache {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "trash.fill")
                    }
                    Text("Очистить кэш аудио")
                }
            }
            .disabled(isClearingCache)
        } header: {
            Text("Оффлайн-кэш аудио")
        } footer: {
            Text("Прослушанные треки сохраняются на устройстве (до 1 ГБ) и при повторном включении играют мгновенно — даже без интернета. При переполнении первыми вытесняются самые старые.")
        }
    }

    // MARK: Статистика прослушивания

    private var statsSection: some View {
        Section {
            NavigationLink {
                StatsView()
            } label: {
                Label("Статистика прослушивания", systemImage: "chart.bar.xaxis")
            }
        } header: {
            Text("Активность")
        } footer: {
            Text("Сколько включалось и сколько звучало, любимые треки и график за неделю. Всё считается на устройстве и никуда не отправляется.")
        }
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
                Text("Автономный плеер YouTube Music: звук играет прямо в приложении через нативный AVPlayer — без Spotify, подписок, WKWebView и внешних программ.")
                Text("Поиск и звук — через свой сервер аудио (backend/ на Render/Koyeb); если он не задан — публичные зеркала Piped/Invidious. Медиатека хранится только на устройстве.")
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

    // MARK: Действия — источники

    private func fillFromStoredValues() {
        backendURL = youTube.backendBaseURL
        pipedMirrors = youTube.pipedInstances
        invidiousMirrors = youTube.invidiousInstances
        youtubeAPIKey = youTube.youTubeAPIKey
        refreshCacheInfo()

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

    private func saveSources() {
        let piped = pipedMirrors
        let invidious = invidiousMirrors
        youTube.saveBackendURL(backendURL)
        youTube.savePipedInstances(piped)
        youTube.saveInvidiousInstances(invidious)
        youTube.saveYouTubeAPIKey(youtubeAPIKey)

        // Мгновенно подтягиваем нормализованные значения в поля.
        backendURL = youTube.backendBaseURL
        pipedMirrors = youTube.pipedInstances
        invidiousMirrors = youTube.invidiousInstances
        sourcesSaved = true
    }

    // MARK: Действия — оффлайн-кэш

    private func refreshCacheInfo() {
        let cache = AppServices.shared.audioCache
        let bytes = cache.totalSizeBytes()
        let count = cache.entryCount()
        cacheSummary = count == 0 ? "пусто" : "\(Self.formattedSize(bytes)) · \(count) тр."
    }

    private func clearAudioCache() {
        isClearingCache = true
        Task { @MainActor in
            AppServices.shared.audioCache.clearAll()
            // Небольшая пауза, чтобы прогресс был заметен и на маленьком кэше.
            try? await Task.sleep(nanoseconds: 300_000_000)
            isClearingCache = false
            refreshCacheInfo()
        }
    }

    private static func formattedSize(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    // MARK: Действия — ИИ

    private var composedConfiguration: AIConfiguration {
        AIConfiguration(
            provider: provider,
            apiKey: apiKey.trimmingCharacters(in: .whitespaces),
            baseURL: baseURL.trimmingCharacters(in: .whitespaces),
            model: modelName.trimmingCharacters(in: .whitespaces)
        )
    }

    private func saveConfiguration() {
        guard !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else {
            errorMessage = "Укажи API-ключ провайдера."
            return
        }
        ai.saveConfiguration(composedConfiguration)
        aiSaved = true
    }

    private func runTest() {
        Task { @MainActor in
            isTesting = true
            aiSaved = false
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
