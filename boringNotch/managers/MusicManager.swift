//
//  MusicManager.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 03/08/24.
//
import AppKit
import Combine
import Defaults
import SwiftUI

let defaultImage: NSImage = .init(
    systemSymbolName: "heart.fill",
    accessibilityDescription: "Album Art"
)!

class MusicManager: ObservableObject {
    // MARK: - Properties
    static let shared = MusicManager()
    private var cancellables = Set<AnyCancellable>()
    private var controllerCancellables = Set<AnyCancellable>()
    private var debounceIdleTask: Task<Void, Never>?

    // Helper to check if macOS has removed support for NowPlayingController
    public private(set) var isNowPlayingDeprecated: Bool = false
    private let mediaChecker = MediaChecker()

    // Active controller
    private var activeController: (any MediaControllerProtocol)?

    // Published properties for UI
    @Published var songTitle: String = "I'm Handsome"
    @Published var artistName: String = "Me"
    @Published var albumArt: NSImage = defaultImage
    @Published var isPlaying = false
    @Published var album: String = "Self Love"
    @Published var isPlayerIdle: Bool = true
    @Published var animations: BoringAnimations = .init()
    @Published var avgColor: NSColor = .white
    @Published var bundleIdentifier: String? = nil
    @Published var songDuration: TimeInterval = 0
    @Published var elapsedTime: TimeInterval = 0
    @Published var timestampDate: Date = .init()
    @Published var playbackRate: Double = 1
    @Published var isShuffled: Bool = false
    @Published var repeatMode: RepeatMode = .off
    @Published var volume: Double = 0.5
    @Published var volumeControlSupported: Bool = true
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Published var usingAppIconForArtwork: Bool = false
    @Published var currentLyrics: String = ""
    @Published var isFetchingLyrics: Bool = false
    @Published var syncedLyrics: [(time: Double, text: String)] = []
    @Published var canFavoriteTrack: Bool = false
    @Published var isFavoriteTrack: Bool = false

    private var lyricsFetchToken = UUID()
    private var lyricsFetchDuration: TimeInterval = 0

    private var artworkData: Data? = nil

    // Store last values at the time artwork was changed
    private var lastArtworkTitle: String = "I'm Handsome"
    private var lastArtworkArtist: String = "Me"
    private var lastArtworkAlbum: String = "Self Love"
    private var lastArtworkBundleIdentifier: String? = nil

    @Published var isFlipping: Bool = false
    private var flipWorkItem: DispatchWorkItem?

    @Published var isTransitioning: Bool = false
    private var transitionWorkItem: DispatchWorkItem?

    // MARK: - Initialization
    init() {
        // Listen for changes to the default controller preference
        NotificationCenter.default.publisher(for: Notification.Name.mediaControllerChanged)
            .sink { [weak self] _ in
                self?.setActiveControllerBasedOnPreference()
            }
            .store(in: &cancellables)

        Defaults.publisher(.enableLyrics)
            .sink { [weak self] _ in
                guard let self, Defaults[.enableLyrics], !self.songTitle.isEmpty else { return }
                self.fetchLyricsIfAvailable(
                    bundleIdentifier: self.bundleIdentifier,
                    title: self.songTitle,
                    artist: self.artistName,
                    duration: self.songDuration > 0 ? self.songDuration : nil
                )
            }
            .store(in: &cancellables)

        // Initialize deprecation check asynchronously
        Task { @MainActor in
            do {
                self.isNowPlayingDeprecated = try await self.mediaChecker.checkDeprecationStatus()
                print("Deprecation check completed: \(self.isNowPlayingDeprecated)")
            } catch {
                print("Failed to check deprecation status: \(error). Defaulting to false.")
                self.isNowPlayingDeprecated = false
            }
            
            // Initialize the active controller after deprecation check
            self.setActiveControllerBasedOnPreference()
        }
    }

    deinit {
        destroy()
    }
    
    public func destroy() {
        debounceIdleTask?.cancel()
        cancellables.removeAll()
        controllerCancellables.removeAll()
        flipWorkItem?.cancel()
        transitionWorkItem?.cancel()

        // Release active controller
        activeController = nil
    }

    // MARK: - Setup Methods
    private func createController(for type: MediaControllerType) -> (any MediaControllerProtocol)? {
        // Cleanup previous controller
        if activeController != nil {
            controllerCancellables.removeAll()
            activeController = nil
        }

        let newController: (any MediaControllerProtocol)?

        switch type {
        case .nowPlaying:
            // Only create NowPlayingController if not deprecated on this macOS version
            if !self.isNowPlayingDeprecated {
                newController = NowPlayingController()
            } else {
                return nil
            }
        case .appleMusic:
            newController = AppleMusicController()
        case .spotify:
            newController = SpotifyController()
        case .youtubeMusic:
            newController = YouTubeMusicController()
        }

        // Set up state observation for the new controller
        if let controller = newController {
            controller.playbackStatePublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] state in
                    guard let self = self,
                          self.activeController === controller else { return }
                    self.updateFromPlaybackState(state)
                }
                .store(in: &controllerCancellables)
        }

        return newController
    }

    private func setActiveControllerBasedOnPreference() {
        let preferredType = Defaults[.mediaController]
        print("Preferred Media Controller: \(preferredType)")

        // If NowPlaying is deprecated but that's the preference, use Apple Music instead
        let controllerType = (self.isNowPlayingDeprecated && preferredType == .nowPlaying)
            ? .appleMusic
            : preferredType

        if let controller = createController(for: controllerType) {
            setActiveController(controller)
        } else if controllerType != .appleMusic, let fallbackController = createController(for: .appleMusic) {
            // Fallback to Apple Music if preferred controller couldn't be created
            setActiveController(fallbackController)
        }
    }

    private func setActiveController(_ controller: any MediaControllerProtocol) {
        // Cancel any existing flip animation
        flipWorkItem?.cancel()

        // Set new active controller
        activeController = controller
        
        self.canFavoriteTrack = controller.supportsFavorite

        // Get current state from active controller
        forceUpdate()
    }

    // MARK: - Update Methods
    @MainActor
    private func updateFromPlaybackState(_ state: PlaybackState) {
        // Check for playback state changes (playing/paused)
        if state.isPlaying != self.isPlaying {
            NSLog("Playback state changed: \(state.isPlaying ? "Playing" : "Paused")")
            withAnimation(.smooth) {
                self.isPlaying = state.isPlaying
                self.updateIdleState(state: state.isPlaying)
            }

            if state.isPlaying && !state.title.isEmpty && !state.artist.isEmpty {
                self.updateSneakPeek()
            }

            if state.isPlaying && Defaults[.enableLyrics] && !state.title.isEmpty
                && self.syncedLyrics.isEmpty && self.currentLyrics.isEmpty && !self.isFetchingLyrics
            {
                self.fetchLyricsIfAvailable(
                    bundleIdentifier: state.bundleIdentifier,
                    title: state.title,
                    artist: state.artist,
                    duration: state.duration > 0 ? state.duration : nil
                )
            }
        }

        // Check for changes in track metadata using last artwork change values
        let titleChanged = state.title != self.lastArtworkTitle
        let artistChanged = state.artist != self.lastArtworkArtist
        let albumChanged = state.album != self.lastArtworkAlbum
        let bundleChanged = state.bundleIdentifier != self.lastArtworkBundleIdentifier

        // Check for artwork changes
        let artworkChanged = state.artwork != nil && state.artwork != self.artworkData
        let hasContentChange = titleChanged || artistChanged || albumChanged || artworkChanged || bundleChanged

        // Handle artwork and visual transitions for changed content
        if hasContentChange {
            self.triggerFlipAnimation()

            if artworkChanged, let artwork = state.artwork {
                self.updateArtwork(artwork)
            } else if state.artwork == nil {
                // Try to use app icon if no artwork but track changed
                if let appIconImage = AppIconAsNSImage(for: state.bundleIdentifier) {
                    self.usingAppIconForArtwork = true
                    self.updateAlbumArt(newAlbumArt: appIconImage)
                }
            }
            self.artworkData = state.artwork

            if artworkChanged || state.artwork == nil {
                // Update last artwork change values
                self.lastArtworkTitle = state.title
                self.lastArtworkArtist = state.artist
                self.lastArtworkAlbum = state.album
                self.lastArtworkBundleIdentifier = state.bundleIdentifier
            }

            // Only update sneak peek if there's actual content and something changed
            if !state.title.isEmpty && !state.artist.isEmpty && state.isPlaying {
                self.updateSneakPeek()
            }

            // Fetch lyrics on content change
            self.fetchLyricsIfAvailable(
                bundleIdentifier: state.bundleIdentifier,
                title: state.title,
                artist: state.artist,
                duration: state.duration > 0 ? state.duration : nil
            )
        }

        let timeChanged = state.currentTime != self.elapsedTime
        let durationChanged = state.duration != self.songDuration
        let playbackRateChanged = state.playbackRate != self.playbackRate
        let shuffleChanged = state.isShuffled != self.isShuffled
        let repeatModeChanged = state.repeatMode != self.repeatMode
        let volumeChanged = state.volume != self.volume
        
        if state.title != self.songTitle {
            self.songTitle = state.title
        }

        if state.artist != self.artistName {
            self.artistName = state.artist
        }

        if state.album != self.album {
            self.album = state.album
        }

        if timeChanged {
            self.elapsedTime = state.currentTime
        }

        if durationChanged {
            self.songDuration = state.duration
            if state.duration > 0 && Defaults[.enableLyrics] && !state.title.isEmpty
                && !isFetchingLyrics && (syncedLyrics.isEmpty || lyricsFetchDuration == 0)
            {
                self.fetchLyricsIfAvailable(
                    bundleIdentifier: state.bundleIdentifier,
                    title: state.title,
                    artist: state.artist,
                    duration: state.duration
                )
            }
        }

        if playbackRateChanged {
            self.playbackRate = state.playbackRate
        }
        
        if shuffleChanged {
            self.isShuffled = state.isShuffled
        }

        if state.bundleIdentifier != self.bundleIdentifier {
            self.bundleIdentifier = state.bundleIdentifier
            // Update volume control support from active controller
            self.volumeControlSupported = activeController?.supportsVolumeControl ?? false
        }

        if repeatModeChanged {
            self.repeatMode = state.repeatMode
        }
        if state.isFavorite != self.isFavoriteTrack {
            self.isFavoriteTrack = state.isFavorite
        }
        
        if volumeChanged {
            self.volume = state.volume
        }
        
        self.timestampDate = state.lastUpdated
    }

    func toggleFavoriteTrack() {
        guard canFavoriteTrack else { return }
        // Toggle based on current state
        setFavorite(!isFavoriteTrack)
    }

    @MainActor
    private func toggleAppleMusicFavorite() async {
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
        guard !runningApps.isEmpty else { return }

        let script = """
        tell application \"Music\"
            if it is running then
                try
                    set loved of current track to (not loved of current track)
                    return loved of current track
                on error
                    return false
                end try
            else
                return false
            end if
        end tell
        """

        if let result = try? await AppleScriptHelper.execute(script) {
            let loved = result.booleanValue
            self.isFavoriteTrack = loved
            self.forceUpdate()
        }
    }

    func setFavorite(_ favorite: Bool) {
        guard canFavoriteTrack else { return }
        guard let controller = activeController else { return }

        Task { @MainActor in
            await controller.setFavorite(favorite)
            try? await Task.sleep(for: .milliseconds(150))
            await controller.updatePlaybackInfo()
        }
    }

    /// Placeholder dislike function
    func dislikeCurrentTrack() {
        setFavorite(false)
    }

    // MARK: - Lyrics
    private func beginLyricsFetch() -> UUID {
        let token = UUID()
        lyricsFetchToken = token
        isFetchingLyrics = true
        currentLyrics = ""
        syncedLyrics = []
        return token
    }

    private func shouldApplyLyricsFetch(_ token: UUID) -> Bool {
        lyricsFetchToken == token
    }

    /// Chinese streaming apps are better served by NetEase search than LRCLIB.
    private func prefersChineseLyricsSource(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return bundleIdentifier == "com.soda.music"
            || bundleIdentifier.contains("netease")
            || bundleIdentifier.contains("qqmusic")
            || bundleIdentifier.contains("kugou")
    }

    private struct LyricsMatchEvaluation {
        let score: Int
        let artistMatched: Bool

        var isConfident: Bool {
            guard score >= 75 else { return false }
            if artistMatched { return score >= 90 }
            return score >= 100
        }
    }

    private func normalizedTrackTitle(_ string: String) -> String {
        var title = normalizedQuery(string)
        title = title.replacingOccurrences(
            of: #"\([^)]*\)"#,
            with: "",
            options: .regularExpression
        )
        title = title.replacingOccurrences(
            of: #"\（[^）]*\）"#,
            with: "",
            options: .regularExpression
        )
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits "Title - Artist" when Now Playing only provides a combined title.
    private func parsedTitleAndArtist(title: String, artist: String) -> (title: String, artist: String) {
        var parsedTitle = normalizedTrackTitle(title)
        var parsedArtist = normalizedQuery(artist).trimmingCharacters(in: .whitespacesAndNewlines)

        if parsedArtist.isEmpty {
            let separators = [" - ", " – ", " — ", " / "]
            for separator in separators {
                if let range = parsedTitle.range(of: separator) {
                    parsedArtist = String(parsedTitle[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    parsedTitle = String(parsedTitle[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
        }

        return (parsedTitle, parsedArtist)
    }

    private func artistMatchTokens(_ artist: String) -> [String] {
        normalizedQuery(artist)
            .lowercased()
            .replacingOccurrences(of: " feat. ", with: "/")
            .replacingOccurrences(of: " ft. ", with: "/")
            .components(separatedBy: CharacterSet(charactersIn: "/、,&|"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
    }

    private func artistsMatch(trackArtist: String, candidateArtist: String) -> Bool {
        let track = normalizedQuery(trackArtist).lowercased()
        let candidate = normalizedQuery(candidateArtist).lowercased()
        if track.isEmpty { return true }
        if candidate == track { return true }
        if candidate.contains(track) || track.contains(candidate) { return true }

        let trackTokens = artistMatchTokens(trackArtist)
        let candidateTokens = artistMatchTokens(candidateArtist)
        guard !trackTokens.isEmpty else { return false }
        return trackTokens.contains { token in
            candidate.contains(token) || candidateTokens.contains(where: { $0.contains(token) || token.contains($0) })
        }
    }

    private func lyricsMatchScore(
        trackTitle: String,
        trackArtist: String,
        candidateTitle: String,
        candidateArtist: String,
        trackDuration: TimeInterval? = nil,
        candidateDuration: TimeInterval? = nil
    ) -> LyricsMatchEvaluation {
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
            if artistsMatch(trackArtist: trackArtist, candidateArtist: candidateArtist) {
                if candidateArtist == artist || candidateArtist.lowercased() == artist {
                    score += 50
                } else {
                    score += 35
                }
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

        return LyricsMatchEvaluation(score: score, artistMatched: artistMatched)
    }

    private func rankedNetEaseSongIds(
        from songs: [[String: Any]],
        title: String,
        artist: String,
        duration: TimeInterval?
    ) -> [Int] {
        var ranked: [(id: Int, score: Int)] = []

        for song in songs {
            guard let id = song["id"] as? Int,
                  let name = song["name"] as? String else { continue }
            let artists = (song["artists"] as? [[String: Any]])?
                .compactMap { $0["name"] as? String }
                .joined(separator: " ") ?? ""
            let candidateDuration = (song["duration"] as? Int).map { TimeInterval($0) / 1000.0 }
            let evaluation = lyricsMatchScore(
                trackTitle: title,
                trackArtist: artist,
                candidateTitle: name,
                candidateArtist: artists,
                trackDuration: duration,
                candidateDuration: candidateDuration
            )
            if evaluation.isConfident {
                ranked.append((id, evaluation.score))
            }
        }

        return ranked.sorted { $0.score > $1.score }.map(\.id)
    }

    private func bestNetEaseSongId(
        from songs: [[String: Any]],
        title: String,
        artist: String,
        duration: TimeInterval?
    ) -> Int? {
        rankedNetEaseSongIds(from: songs, title: title, artist: artist, duration: duration).first
    }

    private func bestKugouSong(
        from songs: [[String: Any]],
        title: String,
        artist: String,
        duration: TimeInterval?
    ) -> [String: Any]? {
        var best: [String: Any]?
        var bestEvaluation = LyricsMatchEvaluation(score: Int.min, artistMatched: false)

        for song in songs {
            let name = (song["songname"] as? String) ?? (song["filename"] as? String) ?? ""
            let singer: String = {
                if let singerName = song["singername"] as? String, !singerName.isEmpty {
                    return singerName
                }
                if let filename = song["filename"] as? String,
                   let separator = filename.range(of: " - ")
                {
                    return String(filename[..<separator.lowerBound]).trimmingCharacters(in: .whitespaces)
                }
                return ""
            }()
            let candidateDuration = (song["duration"] as? Int).map(TimeInterval.init)
            let evaluation = lyricsMatchScore(
                trackTitle: title,
                trackArtist: artist,
                candidateTitle: name,
                candidateArtist: singer,
                trackDuration: duration,
                candidateDuration: candidateDuration
            )
            if evaluation.score > bestEvaluation.score {
                bestEvaluation = evaluation
                best = song
            }
        }

        guard bestEvaluation.isConfident else { return nil }
        return best
    }

    private func finishLyricsFetchFailure(token: UUID) {
        guard shouldApplyLyricsFetch(token) else { return }
        currentLyrics = ""
        syncedLyrics = []
        isFetchingLyrics = false
    }

    private func applyLyricsResult(_ text: String, token: UUID) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard shouldApplyLyricsFetch(token) else { return }
        syncedLyrics = parseLRC(trimmed)
        currentLyrics = plainTextFromLRC(trimmed)
        isFetchingLyrics = false
    }

    @MainActor
    private func fetchLyricsFromKugou(
        title: String,
        artist: String,
        duration: TimeInterval?,
        token: UUID
    ) async {
        let parsed = parsedTitleAndArtist(title: title, artist: artist)
        let keyword = "\(parsed.title) \(parsed.artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard let encodedKeyword = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(
                string: "http://mobileservice.kugou.com/api/v3/search/song?keyword=\(encodedKeyword)&version=9108&plat=0&pagesize=10&page=1"
              ) else {
            finishLyricsFetchFailure(token: token)
            return
        }

        do {
            var searchReq = URLRequest(url: searchURL, timeoutInterval: 10)
            searchReq.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                forHTTPHeaderField: "User-Agent"
            )

            let (searchData, searchResp) = try await URLSession.shared.data(for: searchReq)
            guard let searchHttp = searchResp as? HTTPURLResponse, searchHttp.statusCode == 200,
                  let searchJson = try JSONSerialization.jsonObject(with: searchData) as? [String: Any],
                  let dataObj = searchJson["data"] as? [String: Any] else {
                finishLyricsFetchFailure(token: token)
                return
            }

            let songs = (dataObj["lists"] as? [[String: Any]])
                ?? (dataObj["info"] as? [[String: Any]])
                ?? []
            guard let match = bestKugouSong(from: songs, title: parsed.title, artist: parsed.artist, duration: duration),
                  let hash = match["hash"] as? String,
                  !hash.isEmpty,
                  let lyricSearchURL = URL(string: "http://krcs.kugou.com/search?ver=1&man=yes&client=mobi&hash=\(hash)") else {
                finishLyricsFetchFailure(token: token)
                return
            }

            var lyricSearchReq = URLRequest(url: lyricSearchURL, timeoutInterval: 10)
            lyricSearchReq.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                forHTTPHeaderField: "User-Agent"
            )

            let (lyricSearchData, lyricSearchResp) = try await URLSession.shared.data(for: lyricSearchReq)
            guard let lyricSearchHttp = lyricSearchResp as? HTTPURLResponse, lyricSearchHttp.statusCode == 200,
                  let lyricSearchJson = try JSONSerialization.jsonObject(with: lyricSearchData) as? [String: Any],
                  let candidates = lyricSearchJson["candidates"] as? [[String: Any]],
                  let candidate = candidates.first,
                  let accessKey = candidate["accesskey"] as? String else {
                finishLyricsFetchFailure(token: token)
                return
            }

            let lyricId: String
            if let idString = candidate["id"] as? String {
                lyricId = idString
            } else if let idInt = candidate["id"] as? Int {
                lyricId = String(idInt)
            } else {
                finishLyricsFetchFailure(token: token)
                return
            }

            guard let downloadURL = URL(
                string: "http://lyrics.kugou.com/download?ver=1&client=pc&id=\(lyricId)&accesskey=\(accessKey)&fmt=lrc&charset=utf8"
            ) else {
                finishLyricsFetchFailure(token: token)
                return
            }

            var downloadReq = URLRequest(url: downloadURL, timeoutInterval: 10)
            downloadReq.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                forHTTPHeaderField: "User-Agent"
            )

            let (downloadData, downloadResp) = try await URLSession.shared.data(for: downloadReq)
            guard let downloadHttp = downloadResp as? HTTPURLResponse, downloadHttp.statusCode == 200,
                  let downloadJson = try JSONSerialization.jsonObject(with: downloadData) as? [String: Any],
                  let status = downloadJson["status"] as? Int, status == 200,
                  let contentB64 = downloadJson["content"] as? String,
                  let contentData = Data(base64Encoded: contentB64),
                  let lyricText = String(data: contentData, encoding: .utf8),
                  !lyricText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                finishLyricsFetchFailure(token: token)
                return
            }

            applyLyricsResult(lyricText, token: token)
        } catch {
            finishLyricsFetchFailure(token: token)
        }
    }

    private func fetchLyricsIfAvailable(
        bundleIdentifier: String?,
        title: String,
        artist: String,
        duration: TimeInterval? = nil
    ) {
        guard Defaults[.enableLyrics], !title.isEmpty else {
            DispatchQueue.main.async {
                self.isFetchingLyrics = false
                self.currentLyrics = ""
                self.syncedLyrics = []
            }
            return
        }

        let matchDuration = duration ?? (songDuration > 0 ? songDuration : nil)
        lyricsFetchDuration = matchDuration ?? 0

        // Prefer native Apple Music lyrics when available
        if let bundleIdentifier = bundleIdentifier, bundleIdentifier.contains("com.apple.Music") {
            Task { @MainActor in
                let token = self.beginLyricsFetch()
                let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
                guard !runningApps.isEmpty else {
                    await self.fetchLyricsFromWeb(
                        title: title,
                        artist: artist,
                        duration: matchDuration,
                        token: token
                    )
                    return
                }

                do {
                    let script = """
                    tell application \"Music\"
                        if it is running then
                            if player state is playing or player state is paused then
                                try
                                    set l to lyrics of current track
                                    if l is missing value then
                                        return \"\"
                                    else
                                        return l
                                    end if
                                on error
                                    return \"\"
                                end try
                            else
                                return \"\"
                            end if
                        else
                            return \"\"
                        end if
                    end tell
                    """
                    if let result = try await AppleScriptHelper.execute(script),
                       let lyricsString = result.stringValue,
                       !lyricsString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        guard self.shouldApplyLyricsFetch(token) else { return }
                        self.currentLyrics = lyricsString.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.isFetchingLyrics = false
                        self.syncedLyrics = []
                        return
                    }
                } catch {
                    // fall through to web lookup
                }
                await self.fetchLyricsFromWeb(
                    title: title,
                    artist: artist,
                    duration: matchDuration,
                    token: token
                )
            }
        } else {
            Task { @MainActor in
                let token = self.beginLyricsFetch()
                if bundleIdentifier == "com.soda.music" {
                    await self.fetchLyricsFromSoda(
                        title: title,
                        artist: artist,
                        duration: matchDuration,
                        token: token
                    )
                } else if self.prefersChineseLyricsSource(bundleIdentifier: bundleIdentifier) {
                    await self.fetchLyricsFromNetEase(
                        title: title,
                        artist: artist,
                        duration: matchDuration,
                        token: token
                    )
                } else {
                    await self.fetchLyricsFromWeb(
                        title: title,
                        artist: artist,
                        duration: matchDuration,
                        token: token
                    )
                }
            }
        }
    }

    private func normalizedQuery(_ string: String) -> String {
        string
            .folding(options: .diacriticInsensitive, locale: .current)
            .replacingOccurrences(of: "\u{FFFD}", with: "")
    }

    @MainActor
    private func fetchLyricsFromWeb(
        title: String,
        artist: String,
        duration: TimeInterval?,
        token: UUID
    ) async {
        let cleanTitle = normalizedTrackTitle(title)
        let cleanArtist = normalizedQuery(artist)
        guard let encodedTitle = cleanTitle.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let encodedArtist = cleanArtist.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            await fetchLyricsFromNetEase(title: title, artist: artist, duration: duration, token: token)
            return
        }

        // LRCLIB simple search (no auth): https://lrclib.net/api/search?track_name=...&artist_name=...
        let urlString = "https://lrclib.net/api/search?track_name=\(encodedTitle)&artist_name=\(encodedArtist)"
        guard let url = URL(string: urlString) else {
            await fetchLyricsFromNetEase(title: title, artist: artist, duration: duration, token: token)
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                await fetchLyricsFromNetEase(title: title, artist: artist, duration: duration, token: token)
                return
            }
            if let jsonArray = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
               let first = jsonArray.first {
                // Prefer plain lyrics (syncedLyrics may also be present)
                let plain = (first["plainLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let synced = (first["syncedLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resolved = plain.isEmpty ? synced : plain
                if resolved.isEmpty {
                    // LRCLIB matched but has no lyrics content; try NetEase
                    await fetchLyricsFromNetEase(title: title, artist: artist, duration: duration, token: token)
                    return
                }
                guard shouldApplyLyricsFetch(token) else { return }
                if !synced.isEmpty {
                    self.syncedLyrics = self.parseLRC(synced)
                    self.currentLyrics = plain.isEmpty
                        ? self.plainTextFromLRC(synced)
                        : self.displayableLyricText(plain)
                } else {
                    self.syncedLyrics = []
                    self.currentLyrics = self.displayableLyricText(plain)
                }
                self.isFetchingLyrics = false
            } else {
                // No LRCLIB result; fall back to NetEase Cloud Music
                await fetchLyricsFromNetEase(title: title, artist: artist, duration: duration, token: token)
            }
        } catch {
            await fetchLyricsFromNetEase(title: title, artist: artist, duration: duration, token: token)
        }
    }

    /// Soda Music: search qishui API + share page lyrics, with local disk cache.
    @MainActor
    private func fetchLyricsFromSoda(
        title: String,
        artist: String,
        duration: TimeInterval?,
        token: UUID
    ) async {
        if let cached = SodaMusicLyricsClient.shared.cachedLyrics(
            title: title,
            artist: artist,
            duration: duration
        ) {
            applyLyricsResult(cached, token: token)
            return
        }

        do {
            let lrc = try await SodaMusicLyricsClient.shared.fetchLyrics(
                title: title,
                artist: artist,
                duration: duration
            )
            applyLyricsResult(lrc, token: token)
        } catch {
            await fetchLyricsFromNetEase(title: title, artist: artist, duration: duration, token: token)
        }
    }

    // Fallback lyrics source: NetEase Cloud Music (covers Chinese songs)
    @MainActor
    private func fetchLyricsFromNetEase(
        title: String,
        artist: String,
        duration: TimeInterval?,
        token: UUID
    ) async {
        let parsed = parsedTitleAndArtist(title: title, artist: artist)
        let query = "\(parsed.title) \(parsed.artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(string: "https://music.163.com/api/search/get") else {
            await fetchLyricsFromKugou(title: parsed.title, artist: parsed.artist, duration: duration, token: token)
            return
        }

        do {
            var searchReq = URLRequest(url: searchURL, timeoutInterval: 10)
            searchReq.httpMethod = "POST"
            searchReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            searchReq.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
            searchReq.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                forHTTPHeaderField: "User-Agent"
            )
            searchReq.httpBody = "s=\(encodedQuery)&type=1&limit=10".data(using: .utf8)

            let (searchData, searchResp) = try await URLSession.shared.data(for: searchReq)
            guard let searchHttp = searchResp as? HTTPURLResponse, searchHttp.statusCode == 200,
                  let searchJson = try JSONSerialization.jsonObject(with: searchData) as? [String: Any],
                  let result = searchJson["result"] as? [String: Any],
                  let songs = result["songs"] as? [[String: Any]] else {
                await fetchLyricsFromKugou(title: parsed.title, artist: parsed.artist, duration: duration, token: token)
                return
            }

            let rankedSongIds = rankedNetEaseSongIds(
                from: songs,
                title: parsed.title,
                artist: parsed.artist,
                duration: duration
            )
            for songId in rankedSongIds {
                if let lyricText = await fetchNetEaseLyricsText(songId: songId),
                   !lyricText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    applyLyricsResult(lyricText, token: token)
                    return
                }
            }

            await fetchLyricsFromKugou(title: parsed.title, artist: parsed.artist, duration: duration, token: token)
        } catch {
            await fetchLyricsFromKugou(title: parsed.title, artist: parsed.artist, duration: duration, token: token)
        }
    }

    @MainActor
    private func fetchNetEaseLyricsText(songId: Int) async -> String? {
        guard let lyricsURL = URL(string: "https://music.163.com/api/song/lyric?id=\(songId)&lv=1&tv=-1") else {
            return nil
        }

        var lyricsReq = URLRequest(url: lyricsURL, timeoutInterval: 10)
        lyricsReq.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        lyricsReq.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )

        do {
            let (lyricsData, lyricsResp) = try await URLSession.shared.data(for: lyricsReq)
            guard let lyricsHttp = lyricsResp as? HTTPURLResponse, lyricsHttp.statusCode == 200,
                  let lyricsJson = try JSONSerialization.jsonObject(with: lyricsData) as? [String: Any],
                  let lrc = lyricsJson["lrc"] as? [String: Any],
                  let lyricText = lrc["lyric"] as? String else {
                return nil
            }
            let trimmed = lyricText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            return nil
        }
    }

    // MARK: - Synced lyrics helpers
    private static let lrcTimestampPattern = #"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]"#
    private static let lrcMetadataTagPattern = #"\[(?:ar|ti|al|by|id|hash|sign|qq|total|offset|tool|ve):[^\]]*\]"#

    private func parseLRCTimestampFraction(_ fraction: String) -> Double {
        guard let value = Double(fraction) else { return 0 }
        switch fraction.count {
        case 1: return value / 10.0
        case 2: return value / 100.0
        default: return value / 1_000.0
        }
    }

    private func isMetadataLyricLine(_ text: String) -> Bool {
        text.range(
            of: #"^(作词|作曲|编曲|制作人|混音|监制|吉他|贝斯|和声|录音|混录|母带)"#,
            options: .regularExpression
        ) != nil
    }

    /// Removes all LRC timestamp / tag fragments so only singable text remains.
    func displayableLyricText(_ text: String) -> String {
        var result = text

        if let regex = try? NSRegularExpression(pattern: Self.lrcTimestampPattern) {
            let nsText = result as NSString
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(location: 0, length: nsText.length),
                withTemplate: ""
            )
        }

        if let metaRegex = try? NSRegularExpression(
            pattern: Self.lrcMetadataTagPattern,
            options: [.caseInsensitive]
        ) {
            let nsText = result as NSString
            result = metaRegex.stringByReplacingMatches(
                in: result,
                range: NSRange(location: 0, length: nsText.length),
                withTemplate: ""
            )
        }

        // Clean up orphaned timestamp fragments, e.g. "):18.720]" from malformed LRC.
        if let orphanRegex = try? NSRegularExpression(
            pattern: #"[\(\[]?\d{1,2}[:.]\d{2}(?:\.\d{1,3})?\]"#
        ) {
            let nsText = result as NSString
            result = orphanRegex.stringByReplacingMatches(
                in: result,
                range: NSRange(location: 0, length: nsText.length),
                withTemplate: ""
            )
        }

        return result
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func plainTextFromLRC(_ lrc: String) -> String {
        lrc.split(separator: "\n")
            .compactMap { line -> String? in
                let text = displayableLyricText(String(line))
                guard !text.isEmpty, !isMetadataLyricLine(text) else { return nil }
                return text
            }
            .joined(separator: "\n")
    }

    private func stripRemainingTimestamps(_ text: String) -> String {
        displayableLyricText(text)
    }

    private func syncedLyricLines() -> [(time: Double, text: String)] {
        if !syncedLyrics.isEmpty { return syncedLyrics }
        return parseLRC(currentLyrics)
    }

    private func lyricIndex(in lines: [(time: Double, text: String)], at elapsed: Double) -> Int? {
        guard !lines.isEmpty else { return nil }
        // Keep showing the first singable line before its timestamp (matches legacy behavior).
        if elapsed + 0.05 < lines[0].time {
            return 0
        }

        var low = 0
        var high = lines.count - 1
        var idx = 0
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= elapsed {
                idx = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return idx
    }

    private func parseLRCOffset(_ lrc: String) -> Double {
        guard let regex = try? NSRegularExpression(pattern: #"\[offset:(-?\d+)\]"#) else { return 0 }
        let nsLrc = lrc as NSString
        guard let match = regex.firstMatch(in: lrc, range: NSRange(location: 0, length: nsLrc.length)) else {
            return 0
        }
        let offsetMs = Double(nsLrc.substring(with: match.range(at: 1))) ?? 0
        return offsetMs / 1000.0
    }

    private func parseLRC(_ lrc: String) -> [(time: Double, text: String)] {
        guard let regex = try? NSRegularExpression(pattern: Self.lrcTimestampPattern) else { return [] }
        let offset = parseLRCOffset(lrc)
        var result: [(Double, String)] = []

        lrc.split(separator: "\n").forEach { lineSub in
            let line = String(lineSub)
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            let matches = regex.matches(in: line, range: fullRange)
            guard !matches.isEmpty else { return }

            let text = stripRemainingTimestamps(line)
            guard !text.isEmpty, !isMetadataLyricLine(text) else { return }

            for match in matches {
                let minStr = nsLine.substring(with: match.range(at: 1))
                let secStr = nsLine.substring(with: match.range(at: 2))
                let fracRange = match.range(at: 3)
                let fracStr = fracRange.location != NSNotFound ? nsLine.substring(with: fracRange) : ""
                let minutes = Double(minStr) ?? 0
                let seconds = Double(secStr) ?? 0
                let time = minutes * 60 + seconds + parseLRCTimestampFraction(fracStr) + offset
                result.append((time, text))
            }
        }

        return result.sorted { $0.0 < $1.0 }
    }

    func currentDisplayLyric(at elapsed: Double) -> String {
        let lines = syncedLyricLines()
        if let idx = lyricIndex(in: lines, at: elapsed) {
            return displayableLyricText(lines[idx].text)
        }

        let plain = displayableLyricText(currentLyrics.replacingOccurrences(of: "\n", with: " "))
        guard !plain.isEmpty else { return "" }
        // Non-timestamp plain lyrics can still be shown when no sync data exists.
        guard plain.range(of: #"\[\d{1,2}:\d{2}"#, options: .regularExpression) == nil else { return "" }
        return plain
    }

    func lyricLine(at elapsed: Double) -> String {
        currentDisplayLyric(at: elapsed)
    }

    private func triggerFlipAnimation() {
        // Cancel any existing animation
        flipWorkItem?.cancel()

        // Create a new animation
        let workItem = DispatchWorkItem { [weak self] in
            self?.isFlipping = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self?.isFlipping = false
            }
        }

        flipWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func updateArtwork(_ artworkData: Data) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            if let artworkImage = NSImage(data: artworkData) {
                DispatchQueue.main.async { [weak self] in
                    self?.usingAppIconForArtwork = false
                    self?.updateAlbumArt(newAlbumArt: artworkImage)
                }
            }
        }
    }

    private func updateIdleState(state: Bool) {
        if state {
            isPlayerIdle = false
            debounceIdleTask?.cancel()
        } else {
            debounceIdleTask?.cancel()
            debounceIdleTask = Task { [weak self] in
                guard let self = self else { return }
                try? await Task.sleep(for: .seconds(Defaults[.waitInterval]))
                withAnimation {
                    self.isPlayerIdle = !self.isPlaying
                }
            }
        }
    }

    private var workItem: DispatchWorkItem?

    func updateAlbumArt(newAlbumArt: NSImage) {
        workItem?.cancel()
        withAnimation(.smooth) {
            self.albumArt = newAlbumArt
            if Defaults[.coloredSpectrogram] {
                self.calculateAverageColor()
            }
        }
    }

    // MARK: - Playback Position Estimation
    public func estimatedPlaybackPosition(at date: Date = Date()) -> TimeInterval {
        guard isPlaying else { return min(elapsedTime, songDuration) }

        let timeDifference = date.timeIntervalSince(timestampDate)
        let estimated = elapsedTime + (timeDifference * playbackRate)
        return min(max(0, estimated), songDuration)
    }

    func calculateAverageColor() {
        albumArt.averageColor { [weak self] color in
            DispatchQueue.main.async {
                withAnimation(.smooth) {
                    self?.avgColor = color ?? .white
                }
            }
        }
    }

    private func updateSneakPeek() {
        if isPlaying && Defaults[.enableSneakPeek] {
            if Defaults[.sneakPeekStyles] == .standard {
                coordinator.toggleSneakPeek(status: true, type: .music)
            } else {
                coordinator.toggleExpandingView(status: true, type: .music)
            }
        }
    }

    // MARK: - Public Methods for controlling playback
    func playPause() {
        Task {
            await activeController?.togglePlay()
        }
    }

    func play() {
        Task {
            await activeController?.play()
        }
    }

    func pause() {
        Task {
            await activeController?.pause()
        }
    }

    func toggleShuffle() {
        Task {
            await activeController?.toggleShuffle()
        }
    }

    func toggleRepeat() {
        Task {
            await activeController?.toggleRepeat()
        }
    }
    
    func togglePlay() {
        Task {
            await activeController?.togglePlay()
        }
    }

    func nextTrack() {
        Task {
            await activeController?.nextTrack()
        }
    }

    func previousTrack() {
        Task {
            await activeController?.previousTrack()
        }
    }

    func seek(to position: TimeInterval) {
        Task {
            await activeController?.seek(to: position)
        }
    }
    func skip(seconds: TimeInterval) {
        let newPos = min(max(0, elapsedTime + seconds), songDuration)
        seek(to: newPos)
    }
    
    func setVolume(to level: Double) {
        if let controller = activeController {
            Task {
                await controller.setVolume(level)
            }
        }
    }
    func openMusicApp() {
        guard let bundleID = bundleIdentifier else {
            print("Error: appBundleIdentifier is nil")
            return
        }

        let workspace = NSWorkspace.shared
        if let appURL = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            workspace.openApplication(at: appURL, configuration: configuration) { (app, error) in
                if let error = error {
                    print("Failed to launch app with bundle ID: \(bundleID), error: \(error)")
                } else {
                    print("Launched app with bundle ID: \(bundleID)")
                }
            }
        } else {
            print("Failed to find app with bundle ID: \(bundleID)")
        }
    }

    func forceUpdate() {
        // Request immediate update from the active controller
        Task { [weak self] in
            if self?.activeController?.isActive() == true {
                if let youtubeController = self?.activeController as? YouTubeMusicController {
                    await youtubeController.pollPlaybackState()
                } else {
                    await self?.activeController?.updatePlaybackInfo()
                }
            }
        }
    }
    
    
    func syncVolumeFromActiveApp() async {
        // Check if bundle identifier is valid and if the app is actually running
        guard let bundleID = bundleIdentifier, !bundleID.isEmpty,
              NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == bundleID }) else { return }
        
        var script: String?
        if bundleID == "com.apple.Music" {
            script = """
            tell application "Music"
                if it is running then
                    get sound volume
                else
                    return 50
                end if
            end tell
            """
        } else if bundleID == "com.spotify.client" {
            script = """
            tell application "Spotify"
                if it is running then
                    get sound volume
                else
                    return 50
                end if
            end tell
            """
        } else {
            // For unsupported apps, don't sync volume
            return
        }
        
        if let volumeScript = script,
           let result = try? await AppleScriptHelper.execute(volumeScript) {
            let volumeValue = result.int32Value
            let currentVolume = Double(volumeValue) / 100.0
            
            await MainActor.run {
                if abs(currentVolume - self.volume) > 0.01 {
                    self.volume = currentVolume
                }
            }
        }
    }
}
