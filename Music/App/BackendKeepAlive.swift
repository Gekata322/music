//
//  BackendKeepAlive.swift
//  Music
//
//  Не даёт «Серверу аудио» заснуть, пока приложение активно.
//
//  Бесплатные тарифы Render/Koyeb усыпляют инстанс без трафика: пробуждение
//  занимает до минуты, и первый Play после паузы начинался с долгого ожидания
//  и срывался по таймауту. Пока приложение на переднем плане, сервис пингует
//  {backend}/health каждые 4 минуты и сразу при старте/возврате в приложение —
//  сервер остаётся тёплым, извлечение потока начинается заранее, а не в момент
//  нажатия Play. В фоне таймер останавливается: iOS всё равно не выполняет
//  сетевые задачи приостановленного приложения, а воспроизведение аудио в фоне
//  работает независимо от этих пингов.
//

import Foundation
import UIKit

@MainActor
final class BackendKeepAlive {

    /// Интервал пинга: 4 минуты.
    private let interval: TimeInterval = 4 * 60

    private let youTube: YouTubeMusicService
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    init(youTube: YouTubeMusicService) {
        self.youTube = youTube
    }

    /// Подписывается на события жизненного цикла приложения и делает первый пинг.
    func start() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.activate() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.deactivate() }
        })
        activate() // прогрев сервера сразу при запуске приложения
    }

    private func activate() {
        guard timer == nil else { return }
        ping()
        let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.ping() }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func deactivate() {
        timer?.invalidate()
        timer = nil
    }

    private func ping() {
        Task { await youTube.pingHealth() }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }
}
