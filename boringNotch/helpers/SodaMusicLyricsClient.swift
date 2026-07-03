//
//  SodaMusicLyricsClient.swift
//  boringNotch
//
//  Fetches timed lyrics from Soda Music (汽水音乐) via public search + share page APIs.
//  Reference: https://github.com/CharlesPikachu/musicdl (soda.py, sodautils.py)
//

import Foundation

enum SodaMusicLyricsError: Error {
    case invalidQuery
    case searchFailed
    case noMatch
    case lyricsUnavailable
    case parseFailed
}

/// Client for Soda Music lyrics lookup with in-memory request deduplication and disk cache.
final class SodaMusicLyricsClient {
    static let shared = SodaMusicLyricsClient()

    private let cache = SodaMusicLyricsCache.shared
    private let session: URLSession
    private var inFlightTasks: [String: Task<String, Error>] = [:]
    private let taskLock = NSLock()

    /// Stable pseudo device id so repeated searches look consistent without touching real hardware ids.
    private lazy var deviceId: String = {
        let key = "sodaLyricsDeviceId"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let generated = String(Int.random(in: 1_000_000_000_000_000...9_999_999_999_999_999))
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }()

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config)
    }

    /// Returns cached LRC if available; does not hit the network.
    func cachedLyrics(title: String, artist: String, duration: TimeInterval?) -> String? {
        cache.lyrics(forTitle: title, artist: artist, duration: duration)
    }

    /// Search + share-page fetch with cache and in-flight deduplication.
    func fetchLyrics(title: String, artist: String, duration: TimeInterval?) async throws -> String {
        let lookupKey = cache.lookupKey(title: title, artist: artist, duration: duration)
        if let cached = cache.lyrics(for: lookupKey) {
            return cached
        }

        let existingTask = taskLock.withLock { inFlightTasks[lookupKey] }
        if let existingTask {
            return try await existingTask.value
        }

        let task = Task<String, Error> { [self] in
            defer {
                taskLock.withLock {
                    inFlightTasks.removeValue(forKey: lookupKey)
                }
            }

            if let cached = cache.lyrics(for: lookupKey) {
                return cached
            }

            let trackId = try await searchTrackId(title: title, artist: artist, duration: duration)
            if let cachedById = cache.lyrics(forTrackId: trackId) {
                cache.store(
                    lookupKey: lookupKey,
                    trackId: trackId,
                    title: title,
                    artist: artist,
                    duration: duration,
                    lrc: cachedById
                )
                return cachedById
            }

            let lrc = try await fetchLyricsFromSharePage(trackId: trackId)
            cache.store(
                lookupKey: lookupKey,
                trackId: trackId,
                title: title,
                artist: artist,
                duration: duration,
                lrc: lrc
            )
            return lrc
        }

        taskLock.withLock {
            inFlightTasks[lookupKey] = task
        }

        return try await task.value
    }

    // MARK: - Search

    private struct TrackCandidate {
        let id: String
        let title: String
        let artist: String
        let durationSeconds: TimeInterval?
    }

    private struct MatchEvaluation {
        let score: Int
        let artistMatched: Bool

        var isConfident: Bool {
            guard score >= 75 else { return false }
            if artistMatched { return score >= 90 }
            return score >= 100
        }
    }

    private func searchTrackId(title: String, artist: String, duration: TimeInterval?) async throws -> String {
        let keyword = "\(normalizedTrackTitle(title)) \(artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty,
              let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(
                string: "https://api.qishui.com/luna/pc/search/track?aid=386088&app_name=luna_pc&device_id=\(deviceId)&version_name=3.0.0&device_platform=mac&q=\(encoded)"
              ) else {
            throw SodaMusicLyricsError.invalidQuery
        }

        var request = URLRequest(url: url)
        request.setValue("LunaPC/3.0.0(290101097)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = json["result_groups"] as? [[String: Any]] else {
            throw SodaMusicLyricsError.searchFailed
        }

        var candidates: [TrackCandidate] = []
        for group in groups {
            guard let items = group["data"] as? [[String: Any]] else { continue }
            for item in items {
                guard let entity = item["entity"] as? [String: Any],
                      let track = entity["track"] as? [String: Any],
                      let id = track["id"] as? String,
                      let name = track["name"] as? String else { continue }
                let artists = (track["artists"] as? [[String: Any]])?
                    .compactMap { $0["name"] as? String }
                    .joined(separator: " ") ?? ""
                let durationMs = track["duration"] as? Int
                let durationSeconds = durationMs.map { TimeInterval($0) / 1000.0 }
                candidates.append(
                    TrackCandidate(id: id, title: name, artist: artists, durationSeconds: durationSeconds)
                )
            }
        }

        guard let best = bestMatch(from: candidates, title: title, artist: artist, duration: duration) else {
            throw SodaMusicLyricsError.noMatch
        }
        return best.id
    }

    private func bestMatch(
        from candidates: [TrackCandidate],
        title: String,
        artist: String,
        duration: TimeInterval?
    ) -> TrackCandidate? {
        var best: TrackCandidate?
        var bestEvaluation = MatchEvaluation(score: Int.min, artistMatched: false)

        for candidate in candidates {
            let evaluation = matchScore(
                trackTitle: title,
                trackArtist: artist,
                candidateTitle: candidate.title,
                candidateArtist: candidate.artist,
                trackDuration: duration,
                candidateDuration: candidate.durationSeconds
            )
            if evaluation.score > bestEvaluation.score {
                bestEvaluation = evaluation
                best = candidate
            }
        }

        guard bestEvaluation.isConfident else { return nil }
        return best
    }

    // MARK: - Share page lyrics

    private func fetchLyricsFromSharePage(trackId: String) async throws -> String {
        guard let url = URL(string: "https://music.douyin.com/qishui/share/track?track_id=\(trackId)") else {
            throw SodaMusicLyricsError.lyricsUnavailable
        }

        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else {
            throw SodaMusicLyricsError.lyricsUnavailable
        }

        guard let lrc = parseSharePageLyrics(html: html), !lrc.isEmpty else {
            throw SodaMusicLyricsError.parseFailed
        }
        return lrc
    }

    /// Parses `_ROUTER_DATA` embedded in the share page HTML and converts sentences to LRC.
    private func parseSharePageLyrics(html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"_ROUTER_DATA\s*=\s*(\{[\s\S]*?\});"#),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let jsonRange = Range(match.range(at: 1), in: html),
              let jsonData = html[jsonRange].data(using: .utf8),
              let routerData = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let loaderData = routerData["loaderData"] as? [String: Any],
              let trackPage = loaderData["track_page"] as? [String: Any],
              let audioOption = trackPage["audioWithLyricsOption"] as? [String: Any],
              let lyrics = audioOption["lyrics"] as? [String: Any],
              let sentences = lyrics["sentences"] as? [[String: Any]],
              !sentences.isEmpty else {
            return nil
        }

        let lines: [String] = sentences.compactMap { sentence in
            guard let startMs = sentence["startMs"] as? Int else { return nil }
            let text = (sentence["text"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty, !isMetadataLyricLine(text) else { return nil }
            return "\(formatLRCTimestamp(ms: startMs))\(text)"
        }

        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }

    private func formatLRCTimestamp(ms: Int) -> String {
        let minutes = ms / 60_000
        let seconds = (ms % 60_000) / 1_000
        let millis = ms % 1_000
        return String(format: "[%02d:%02d.%03d]", minutes, seconds, millis)
    }

    private func isMetadataLyricLine(_ text: String) -> Bool {
        text.range(
            of: #"^(作词|作曲|编曲|制作人|混音|监制|吉他|贝斯|和声|录音|混录|母带)"#,
            options: .regularExpression
        ) != nil
    }

    // MARK: - Matching helpers (aligned with MusicManager strict matching)

    private func normalizedQuery(_ string: String) -> String {
        string
            .folding(options: .diacriticInsensitive, locale: .current)
            .replacingOccurrences(of: "\u{FFFD}", with: "")
    }

    private func normalizedTrackTitle(_ string: String) -> String {
        var title = normalizedQuery(string)
        title = title.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        title = title.replacingOccurrences(of: #"\（[^）]*\）"#, with: "", options: .regularExpression)
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matchScore(
        trackTitle: String,
        trackArtist: String,
        candidateTitle: String,
        candidateArtist: String,
        trackDuration: TimeInterval?,
        candidateDuration: TimeInterval?
    ) -> MatchEvaluation {
        let title = normalizedTrackTitle(trackTitle).lowercased()
        let artist = normalizedQuery(trackArtist).lowercased()
        let candidateTitle = normalizedTrackTitle(candidateTitle).lowercased()
        let candidateArtist = normalizedQuery(candidateArtist).lowercased()

        var score = 0
        var artistMatched = artist.isEmpty

        if candidateTitle == title {
            score += 100
        } else if candidateTitle.contains(title) || title.contains(candidateTitle) {
            let shorter = min(candidateTitle.count, title.count)
            let longer = max(candidateTitle.count, title.count)
            let ratio = longer > 0 ? Double(shorter) / Double(longer) : 0
            if ratio >= 0.82 {
                score += 75
            } else if ratio >= 0.65 {
                score += 50
            }
        }

        if !artist.isEmpty {
            if candidateArtist == artist {
                score += 50
                artistMatched = true
            } else if candidateArtist.contains(artist) || artist.contains(candidateArtist) {
                score += 35
                artistMatched = true
            } else {
                score -= 45
            }
        }

        if let trackDuration, trackDuration > 0, let candidateDuration, candidateDuration > 0 {
            let diff = abs(trackDuration - candidateDuration)
            if diff <= 3 {
                score += 40
            } else if diff <= 8 {
                score += 25
            } else if diff <= 15 {
                score += 10
            } else if diff > 25 {
                score -= 55
            }
        }

        return MatchEvaluation(score: score, artistMatched: artistMatched)
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
