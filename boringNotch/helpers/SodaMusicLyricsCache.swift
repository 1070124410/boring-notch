//
//  SodaMusicLyricsCache.swift
//  boringNotch
//
//  Persists Soda Music lyrics locally so the same track is not fetched repeatedly.
//

import Foundation

struct SodaLyricsCacheRecord: Codable {
    let lookupKey: String
    let trackId: String
    let title: String
    let artist: String
    let durationSeconds: Double?
    let lrc: String
    let fetchedAt: Date
}

/// Disk cache for Soda Music lyrics keyed by normalized title/artist/duration and track id.
final class SodaMusicLyricsCache {
    static let shared = SodaMusicLyricsCache()

    private let cacheDirectory: URL
    private let indexURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let queue = DispatchQueue(label: "com.boringnotch.soda-lyrics-cache")

    private init() {
        let fileManager = FileManager.default
        let support = try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        cacheDirectory = (support ?? fileManager.temporaryDirectory)
            .appendingPathComponent("boringNotch", isDirectory: true)
            .appendingPathComponent("SodaLyricsCache", isDirectory: true)
        indexURL = cacheDirectory.appendingPathComponent("index.json")
        encoder = JSONEncoder()
        decoder = JSONDecoder()
        encoder.outputFormatting = [.sortedKeys]
        decoder.dateDecodingStrategy = .iso8601
        encoder.dateEncodingStrategy = .iso8601
        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    func lookupKey(title: String, artist: String, duration: TimeInterval?) -> String {
        let normalizedTitle = SodaMusicLyricsCache.normalize(title)
        let normalizedArtist = SodaMusicLyricsCache.normalize(artist)
        let durationPart: String
        if let duration, duration > 0 {
            durationPart = String(format: "%.0f", duration.rounded())
        } else {
            durationPart = "0"
        }
        return "\(normalizedTitle)|\(normalizedArtist)|\(durationPart)"
    }

    func lyrics(for lookupKey: String) -> String? {
        queue.sync {
            guard let record = loadIndex()[lookupKey],
                  !record.lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return record.lrc
        }
    }

    func lyrics(forTitle title: String, artist: String, duration: TimeInterval?) -> String? {
        lyrics(for: lookupKey(title: title, artist: artist, duration: duration))
    }

    func store(
        lookupKey: String,
        trackId: String,
        title: String,
        artist: String,
        duration: TimeInterval?,
        lrc: String
    ) {
        queue.sync {
            var index = loadIndex()
            let record = SodaLyricsCacheRecord(
                lookupKey: lookupKey,
                trackId: trackId,
                title: title,
                artist: artist,
                durationSeconds: duration,
                lrc: lrc,
                fetchedAt: Date()
            )
            index[lookupKey] = record
            index["track:\(trackId)"] = record
            saveIndex(index)

            let trackFile = cacheDirectory.appendingPathComponent("\(trackId).lrc")
            try? lrc.write(to: trackFile, atomically: true, encoding: .utf8)
        }
    }

    func lyrics(forTrackId trackId: String) -> String? {
        queue.sync {
            if let record = loadIndex()["track:\(trackId)"],
               !record.lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return record.lrc
            }

            let trackFile = cacheDirectory.appendingPathComponent("\(trackId).lrc")
            guard let lrc = try? String(contentsOf: trackFile, encoding: .utf8),
                  !lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return lrc
        }
    }

    private func loadIndex() -> [String: SodaLyricsCacheRecord] {
        guard let data = try? Data(contentsOf: indexURL),
              let index = try? decoder.decode([String: SodaLyricsCacheRecord].self, from: data) else {
            return [:]
        }
        return index
    }

    private func saveIndex(_ index: [String: SodaLyricsCacheRecord]) {
        guard let data = try? encoder.encode(index) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private static func normalize(_ string: String) -> String {
        string
            .folding(options: .diacriticInsensitive, locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}
