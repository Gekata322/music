//
//  PlayerViewModel.swift
//  Music
//
//  ViewModel таба «Плеер»: состояние Spotify Connect (текущий трек, прогресс,
//  устройство) и команды воспроизведения. Состояние опрашивается каждые 5 секунд,
//  прогресс между опросами локально сглаживается каждую секунду.
//
//  Звук играет там, где запущено приложение Spotify (Spotify Connect);
//  этот экран — пульт. Управление требует Spotify Premium.
//

import Foundation

@MainActor
final class PlayerViewModel: ObservableObject {

    // MARK: Состояние для UI

    @Published private(set) var track: SpotifyTrack?
    @Published private(set) var isPlaying = false
    @Published private(set) var positionMS = 0
    @Published private(set) var durationMS = 0
    @Published private(set) var deviceName: String?
    @Published private(set) var devices: [SpotifyDevice] = []
    @Published private(set) var selectedDeviceID: String?
    @Published private(set) var isBusy = false
    @Published private(set) var isPremium = false
    @Published var errorMessage: String?

    private let api = AppServices.shared.apiService
    private let auth = AppServices.shared.authService

    private var stateTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?

    // MARK: Производные значения

    var progress: Double {
        guard durationMS > 0 else { return 0 }
        return min(max(Double(positionMS) / Double(durationMS), 0), 1)
    }

    var formattedPosition: String { Self.formatTime(positionMS) }
    var formattedDuration: String { Self.formatTime(durationMS) }

    private static func formatTime(_ ms: Int) -> String {
        let seconds = max(ms, 0) / 1000
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: Жизненный цикл наблюдения (вызывается из View)

    func startObserving() {
        stopObserving()
        isPremium = auth.hasPremium
        refreshDevices()

        // Опрос состояния плеера каждые 5 секунд
        stateTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshPlaybackState()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }

        // Локальное сглаживание прогресса каждую секунду между опросами
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.advanceLocalProgress()
            }
        }
    }

    func stopObserving() {
        stateTask?.cancel()
        stateTask = nil
        tickTask?.cancel()
        tickTask = nil
    }

    // MARK: Обновление данных

    func refreshPlaybackState() async {
        do {
            let state = try await api.fetchPlaybackState()
            apply(state)
        } catch {
            // Фоновый поллинг: ошибки не показываем, чтобы не заспамить алертами.
        }
    }

    func refreshDevices() {
        Task { @MainActor in
            do {
                devices = try await api.fetchAvailableDevices()
                if selectedDeviceID == nil || !devices.contains(where: { $0.id == selectedDeviceID }) {
                    selectedDeviceID = devices.first(where: { $0.isActive })?.id ?? devices.first?.id
                }
            } catch {
                // Список устройств некритичен — молча пропускаем
            }
        }
    }

    private func apply(_ state: SpotifyPlaybackState?) {
        track = state?.item
        isPlaying = state?.isPlaying ?? false

        // API иногда опускает progress_ms — не сбрасываем прогресс в ноль
        if let progress = state?.progressMS {
            positionMS = progress
        }
        if let duration = state?.item?.durationMS {
            durationMS = duration
        }

        if let device = state?.device {
            deviceName = device.name
            selectedDeviceID = device.id
        } else if state == nil {
            deviceName = nil
        }
    }

    /// Локальное сглаживание прогресса между опросами API.
    private func advanceLocalProgress() {
        guard isPlaying, durationMS > 0 else { return }
        positionMS = min(positionMS + 1000, durationMS)
    }

    // MARK: Действия

    func togglePlayPause() {
        perform {
            if self.isPlaying {
                try await self.api.pausePlayback()
            } else {
                try await self.api.resumePlayback()
            }
        }
    }

    func next() {
        perform { try await self.api.skipToNext() }
    }

    func previous() {
        perform { try await self.api.skipToPrevious() }
    }

    func select(device: SpotifyDevice) {
        selectedDeviceID = device.id
        deviceName = device.name
        perform { try await self.api.transferPlayback(to: device.id, play: false) }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        Task { @MainActor in
            isBusy = true
            defer { isBusy = false }
            do {
                try await action()
                // Spotify применяет команды не мгновенно — короткая пауза перед синхронизацией
                try? await Task.sleep(nanoseconds: 600_000_000)
                await refreshPlaybackState()
            } catch {
                errorMessage = error.userMessage
            }
        }
    }
}
