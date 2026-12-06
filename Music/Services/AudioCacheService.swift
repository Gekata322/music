//
//  AudioCacheService.swift
//  Music
//
//  Оффлайн-кэш прослушанных треков на диске устройства.
//    - Файлы: <caches>/AudioCache/<videoId>.audio
//    - Лимит 1 ГБ: при переполнении первыми вытесняются самые старые (LRU
//      по дате последнего воспроизведения);
//    - Хит кэша = AVPlayer играет локальный файл мгновенно: без сети, без
//      сервера и без ожидания извлечения потока;
//    - Трек, начавший играть с сервера, докачивается в фон в кэш — следующий
//      запуск открывается мгновенно даже без интернета.
//
//  Все операции с файлами идут через внутреннюю последовательную очередь,
//  поэтому сервис безопасно вызывать и с главного потока, и из фоновых задач.
//

import Foundation

final class AudioCacheService {

    /// Ёмкость кэша: 1 ГБ.
    static let capacityBytes: UInt64 = 1 << 30

    /// Минимальный разумный размер аудиофайла: всё меньше — мусор
    /// (страница ошибки, пустой ответ) и в кэш не попадает.
    private static let minValidFileSize: UInt64 = 64 * 1024

    private let queue = DispatchQueue(label: "music.audio.cache")
    private let directory: URL

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        directory = caches.appendingPathComponent("AudioCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: Чтение

    /// Локальный файл трека, если он уже в кэше и валиден по размеру.
    /// Заодно обновляет дату доступа — LRU вытесняет давно не игравшие треки.
    func cachedFile(for videoId: String) -> URL? {
        // Тело вынесено в отдельный метод: замыкание queue.sync, внутри guard
        // которого стоит return nil, не компилируется — тип результата такого
        // замыкания Swift выводит как URL (не Optional) и отклоняет литерал
        // nil ('nil' is not compatible with closure result type).
        queue.sync { cachedFileUnchecked(for: videoId) }
    }

    /// Вызывается только внутри queue.sync (см. cachedFile(for:)).
    private func cachedFileUnchecked(for videoId: String) -> URL? {
        let url = fileURL(for: videoId)
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        guard size >= Self.minValidFileSize else {
            try? FileManager.default.removeItem(at: url) // битый/недокачанный — убираем
            return nil
        }
        // Обновляем дату доступа для LRU (правильный API — setAttributes).
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return url
    }

    /// Есть ли трек в оффлайн-кэше.
    func hasCachedFile(for videoId: String) -> Bool {
        cachedFile(for: videoId) != nil
    }

    // MARK: Запись

    /// Кладёт скачанный файл в кэш: проверяет, что это действительно аудио
    /// (m4a-контейнер ftyp или mp3-заголовок), переносит в каталог кэша и
    /// вытесняет старые записи при переполнении.
    func storeDownloadedFile(at tempURL: URL, for videoId: String) {
        queue.sync {
            guard FileManager.default.fileExists(atPath: tempURL.path) else { return }
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let attributes = try? FileManager.default.attributesOfItem(atPath: tempURL.path)
            let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
            guard size >= Self.minValidFileSize, Self.looksLikeAudio(tempURL) else { return }

            let destination = fileURL(for: videoId)
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.moveItem(at: tempURL, to: destination)
            } catch {
                return // tempURL уже удалён через defer
            }
            enforceCapacityLimit()
        }
    }

    // MARK: Статистика и очистка

    /// Сколько места занимает кэш, байт.
    func totalSizeBytes() -> UInt64 {
        queue.sync { enumerateFiles().reduce(0) { $0 + $1.fileSize } }
    }

    /// Сколько треков лежит в кэше.
    func entryCount() -> Int {
        queue.sync { enumerateFiles().count }
    }

    /// Полная очистка кэша (кнопка в Настройках).
    func clearAll() {
        queue.sync {
            for file in enumerateFiles() {
                try? FileManager.default.removeItem(at: file.url)
            }
        }
    }

    // MARK: Внутреннее

    private func enumerateFiles() -> [(url: URL, fileSize: UInt64, modified: Date)] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return contents.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            else { return nil }
            return (url,
                    UInt64(values.fileSize ?? 0),
                    values.contentModificationDate ?? .distantPast)
        }
    }

    /// LRU: пока кэш больше лимита, удаляем самые старые по дате изменения файлы.
    private func enforceCapacityLimit() {
        var files = enumerateFiles().sorted { $0.modified < $1.modified }
        var total = files.reduce(UInt64(0)) { $0 + $1.fileSize }
        while total > Self.capacityBytes, !files.isEmpty {
            let oldest = files.removeFirst()
            try? FileManager.default.removeItem(at: oldest.url)
            total -= oldest.fileSize
        }
    }

    private func fileURL(for videoId: String) -> URL {
        directory.appendingPathComponent(sanitizedId(videoId) + ".audio", isDirectory: false)
    }

    /// videoId содержит только [A-Za-z0-9_-] (YouTube-id или sc_<число>), но
    /// на всякий случай вырезаем всё, что опасно для пути файловой системы.
    private func sanitizedId(_ videoId: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let cleaned = String(videoId.map { allowed.contains($0) ? $0 : "_" })
        return cleaned.isEmpty ? "unknown" : String(cleaned.prefix(128))
    }

    /// Грубая проверка «похоже на аудио»: m4a (ftyp на смещении 4) или mp3
    /// (ID3-тег / MPEG frame sync). Отсекает HTML-страницы ошибок от сервера.
    private static func looksLikeAudio(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let header = try? handle.read(upToCount: 16),
              header.count >= 4 else { return false }
        let bytes = [UInt8](header)
        let ftyp = Array("ftyp".utf8)
        let id3 = Array("ID3".utf8)
        if bytes.count >= 12, Array(bytes[4..<8]) == ftyp { return true }
        if Array(bytes[0..<3]) == id3 { return true }
        if bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0 { return true } // MPEG frame sync
        return false
    }
}
