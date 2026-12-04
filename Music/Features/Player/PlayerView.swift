//
//  PlayerView.swift
//  Music
//
//  Таб «Плеер»: текущий трек Spotify Connect, прогресс и управление
//  (предыдущий / play-pause / следующий) + выбор устройства Spotify Connect.
//  Звук играет в приложении Spotify — этот экран является пультом.
//

import SwiftUI

struct PlayerView: View {
    @StateObject private var model = PlayerViewModel()
    @State private var isDeviceSheetShown = false

    var body: some View {
        NavigationStack {
            Group {
                if let track = model.track {
                    playerContent(track)
                } else {
                    emptyState
                }
            }
            .navigationTitle("Плеер")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    deviceButton
                }
            }
            .sheet(isPresented: $isDeviceSheetShown) {
                DeviceSelectionSheet(model: model)
            }
        }
        .onAppear { model.startObserving() }
        .onDisappear { model.stopObserving() }
        .errorAlert($model.errorMessage)
    }

    // MARK: Текущий трек

    private func playerContent(_ track: SpotifyTrack) -> some View {
        VStack(spacing: 22) {
            TrackCover(url: track.coverURL, size: 280)
                .shadow(color: .black.opacity(0.6), radius: 16)

            VStack(spacing: 6) {
                Text(track.name)
                    .font(.title2.bold())
                    .lineLimit(2)
                    .multilineTextAlignment(.center)

                Text(track.artistNames)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            VStack(spacing: 6) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.15))
                        Capsule()
                            .fill(Theme.accent)
                            .frame(width: proxy.size.width * model.progress)
                    }
                }
                .frame(height: 6)

                HStack {
                    Text(model.formattedPosition)
                    Spacer()
                    Text(model.formattedDuration)
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)

            controls

            if !model.isPremium {
                Label("Управление воспроизведением требует Spotify Premium", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Spacer(minLength: 0)
        }
        .padding(24)
    }

    private var controls: some View {
        HStack(spacing: 40) {
            Button {
                model.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.title2)
            }
            .disabled(model.isBusy)

            Button {
                model.togglePlayPause()
            } label: {
                ZStack {
                    Image(systemName: model.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 68))
                        .foregroundStyle(Theme.accent)
                    if model.isBusy {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                    }
                }
            }
            .disabled(model.isBusy)

            Button {
                model.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title2)
            }
            .disabled(model.isBusy)
        }
        .buttonStyle(.plain)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.note")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)

            Text("Ничего не играет")
                .font(.title3.weight(.semibold))

            Text("Запусти Spotify на любом устройстве или подбери треки во вкладке «ИИ-Диджей».")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var deviceButton: some View {
        Button {
            model.refreshDevices()
            isDeviceSheetShown = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "hifispeaker.2.fill")
                Text(model.deviceName ?? "Устройство")
                    .lineLimit(1)
            }
            .font(.footnote.weight(.medium))
        }
    }
}

// MARK: - Выбор устройства Spotify Connect

struct DeviceSelectionSheet: View {
    @ObservedObject var model: PlayerViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.devices.isEmpty {
                    Text("Устройства не найдены. Открой приложение Spotify на телефоне, компьютере или колонке — они появятся здесь.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.devices) { device in
                        Button {
                            model.select(device: device)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.name)
                                    Text(Self.deviceTypeLabel(device.type))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if device.id == model.selectedDeviceID {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Устройства Spotify")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .errorAlert($model.errorMessage)
    }

    /// Человекочитаемое имя типа устройства ("Computer" -> "Компьютер").
    private static func deviceTypeLabel(_ type: String) -> String {
        switch type {
        case "Computer": return "Компьютер"
        case "Smartphone": return "Телефон"
        case "Tablet": return "Планшет"
        case "Speaker": return "Колонка"
        case "TV": return "ТВ"
        case "CastAudio": return "Chromecast"
        case "Webcast": return "Веб-плеер"
        default: return type
        }
    }
}
