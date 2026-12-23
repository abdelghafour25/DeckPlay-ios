import Foundation
import SwiftUI
import Combine
import AVFoundation
import CoreMedia
import MediaPlayer
import MobileVLCKit

private struct PersistedDeckState: Codable {
    var shuffleQueue: [String]
    var currentIndex: Int
    var lastPlayedID: String?
}

final class AudioPlayerManager: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    @Published var tracks: [Track] = []
    @Published var shuffleQueue: [String] = []
    @Published var currentIndex: Int = 0
    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isSeeking: Bool = false
    @Published var artworkMap: [String: UIImage] = [:]
    @Published var durationMap: [String: Double] = [:]
    @Published var isFetchingCovers: Bool = false
    @Published var pendingCoverCount: Int = 0
    @Published var statusMessage: String?

    private let vlcPlayer = VLCMediaPlayer()
    private var progressTimer: Timer?
    private var isTransitioning = false
    private var hasPlaybackStartedForCurrentTrack = false
    private var playStartDate: Date = .distantPast
    private var lastSeekDate: Date = .distantPast
    private var didAdvanceForCurrentTrack = false
    private var shouldResumeAfterInterruption = false
    private var lastPlayedID: String?

    private let stateKey = "deckplay_deck_state_v1"
    private let coverAttemptsKey = "deckplay_cover_attempts_v1"
    private let coverRetryInterval: TimeInterval = 14 * 86_400

    private let disconnectOutputPorts: Set<AVAudioSession.Port> = [
        .bluetoothA2DP,
        .bluetoothHFP,
        .bluetoothLE,
        .headphones,
        .usbAudio,
        .airPlay,
        .carAudio
    ]

    private var coverAttempts: [String: Double] = [:]
    private var coverFetchQueue: [String] = []
    private var queuedCoverIDs: Set<String> = []
    private var coverFetchTask: Task<Void, Never>?
    private lazy var fallbackLockScreenArtwork: UIImage = DeckCardPlaceholderRenderer.makeImage(size: 512)

    private var lastReportedDuration: Double = -1
    private var lastReportedTime: Double = 0
    private var lastReportedDate: Date = Date()
    private var lastReportedPlaying: Bool = false
    private var lastReportedTrackID: String?

    private var trackMap: [String: Track] {
        Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
    }

    var currentTrack: Track? {
        guard shuffleQueue.indices.contains(currentIndex) else { return nil }
        return trackMap[shuffleQueue[currentIndex]]
    }

    var upNextTracks: [Track] {
        guard !shuffleQueue.isEmpty, currentIndex + 1 < shuffleQueue.count else { return [] }
        return shuffleQueue[(currentIndex + 1)...].compactMap { trackMap[$0] }
    }

    var playedTracks: [Track] {
        guard currentIndex > 0, !shuffleQueue.isEmpty else { return [] }
        let safeEnd = min(currentIndex, shuffleQueue.count)
        return shuffleQueue[0..<safeEnd].compactMap { trackMap[$0] }
    }

    override init() {
        super.init()
        vlcPlayer.delegate = self
        loadCoverAttempts()
        configureAudioSession()
        configureAudioSessionObservers()
        configureRemoteCommands()
        loadStateAndScan()
        startProgressTimer()
    }

    deinit {
        coverFetchTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        progressTimer?.invalidate()
        vlcPlayer.stop()
    }

    // MARK: - Audio Session, Route Disconnect & Lock Screen / AirPods Controls

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback {
                try session.setCategory(.playback, mode: .default)
            }
            try session.setActive(true)
        } catch {
            statusMessage = "Audio session warning: \(error.localizedDescription)"
        }
    }

    private func configureAudioSessionObservers() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        center.addObserver(
            self,
            selector: #selector(handleAudioRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: session
        )

        center.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: session
        )
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }

        if reason == .oldDeviceUnavailable {
            let previousRoute = userInfo[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let disconnectedExternalAudio = previousRoute?.outputs.contains {
                disconnectOutputPorts.contains($0.portType)
            } ?? true

            guard disconnectedExternalAudio else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.shouldResumeAfterInterruption = false
                if self.isPlaying || self.vlcPlayer.isPlaying {
                    self.pause()
                }
            }
        }
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch type {
            case .began:
                var isRouteDisconnect = false
                if #available(iOS 17.0, *),
                   let reasonValue = userInfo[AVAudioSessionInterruptionReasonKey] as? UInt,
                   let reason = AVAudioSession.InterruptionReason(rawValue: reasonValue),
                   reason == .routeDisconnected {
                    isRouteDisconnect = true
                }

                if isRouteDisconnect {
                    self.shouldResumeAfterInterruption = false
                    if self.isPlaying || self.vlcPlayer.isPlaying {
                        self.pause()
                    }
                } else {
                    let wasPlaying = self.isPlaying || self.vlcPlayer.isPlaying
                    if wasPlaying {
                        self.pause()
                    }
                    self.shouldResumeAfterInterruption = wasPlaying
                }

            case .ended:
                defer { self.shouldResumeAfterInterruption = false }
                guard self.shouldResumeAfterInterruption,
                      let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt else {
                    return
                }
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                if options.contains(.shouldResume) {
                    self.resume()
                }

            @unknown default:
                break
            }
        }
    }

    private func configureRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.addTarget { [weak self] _ in
            self?.resume()
            return .success
        }

        commandCenter.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }

        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayPause()
            return .success
        }

        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.nextTrack()
            return .success
        }

        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.previousTrack()
            return .success
        }

        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            self.seek(to: posEvent.positionTime)
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            lastReportedTrackID = nil
            lastReportedDuration = -1
            lastReportedTime = 0
            lastReportedPlaying = false
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]

        // Only send duration once known so iOS shows exact timer immediately instead of --:--
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }

        let displayArtwork = artworkMap[track.id] ?? fallbackLockScreenArtwork
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: displayArtwork.size) { _ in displayArtwork }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        lastReportedTrackID = track.id
        lastReportedDuration = duration
        lastReportedTime = currentTime
        lastReportedDate = Date()
        lastReportedPlaying = isPlaying
    }

    // MARK: - Persistence Helpers

    private func loadCoverAttempts() {
        if let dict = UserDefaults.standard.dictionary(forKey: coverAttemptsKey) as? [String: Double] {
            coverAttempts = dict
        }
    }

    private func saveCoverAttempts() {
        UserDefaults.standard.set(coverAttempts, forKey: coverAttemptsKey)
    }

    private func loadStateAndScan() {
        if let data = UserDefaults.standard.data(forKey: stateKey),
           let saved = try? JSONDecoder().decode(PersistedDeckState.self, from: data) {
            shuffleQueue = saved.shuffleQueue
            currentIndex = saved.currentIndex
            lastPlayedID = saved.lastPlayedID
        }
        scanLibrary()
    }

    private func saveState() {
        let state = PersistedDeckState(
            shuffleQueue: shuffleQueue,
            currentIndex: currentIndex,
            lastPlayedID: lastPlayedID
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: stateKey)
        }
    }

    // MARK: - Library Scanning & Importing

    func scanLibrary() {
        let fm = FileManager.default
        let musicDir = Track.musicDirectoryURL
        let rootDocs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // Move only supported audio/media files dropped into top-level Documents into Documents/Music
        if let topItems = try? fm.contentsOfDirectory(at: rootDocs, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for item in topItems {
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true, Track.isSupportedMediaFile(item) else { continue }
                let dest = uniqueDestinationURL(for: item.lastPathComponent, in: musicDir)
                try? fm.moveItem(at: item, to: dest)
            }
        }

        guard let urls = try? fm.contentsOfDirectory(
            at: musicDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let fileNames = urls
            .filter {
                (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true &&
                Track.isSupportedMediaFile($0)
            }
            .map(\.lastPathComponent)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        let validSet = Set(fileNames)
        durationMap = durationMap.filter { validSet.contains($0.key) }
        artworkMap = artworkMap.filter { validSet.contains($0.key) }
        coverAttempts = coverAttempts.filter { validSet.contains($0.key) }
        saveCoverAttempts()

        let existingMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let updatedTracks = fileNames.map { existingMap[$0] ?? Track.fallback(forFileName: $0) }
        tracks = updatedTracks

        reconcileQueueWithLibrary()

        for track in updatedTracks where artworkMap[track.id] == nil || durationMap[track.id] == nil {
            loadMetadata(for: track)
        }
    }

    private func reconcileQueueWithLibrary() {
        let validIDs = Set(tracks.map(\.id))

        let currentIDBeforeFilter: String? = shuffleQueue.indices.contains(currentIndex)
            ? shuffleQueue[currentIndex]
            : nil

        shuffleQueue = shuffleQueue.filter { validIDs.contains($0) }

        var seen = Set<String>()
        shuffleQueue = shuffleQueue.filter { seen.insert($0).inserted }

        if let cid = currentIDBeforeFilter, let newIdx = shuffleQueue.firstIndex(of: cid) {
            currentIndex = newIdx
        } else if shuffleQueue.isEmpty {
            currentIndex = 0
        } else {
            currentIndex = min(currentIndex, shuffleQueue.count - 1)
        }

        let queuedSet = Set(shuffleQueue)
        let missing = tracks.map(\.id).filter { !queuedSet.contains($0) }

        if !missing.isEmpty {
            if shuffleQueue.isEmpty {
                shuffleQueue = fisherYates(missing)
                currentIndex = 0
            } else {
                var rng = SystemRandomNumberGenerator()
                let insertStart = min(currentIndex + 1, shuffleQueue.count)
                for id in missing {
                    let pos = Int.random(in: insertStart...shuffleQueue.count, using: &rng)
                    shuffleQueue.insert(id, at: pos)
                }
            }
        }

        saveState()
    }

    func importFiles(from urls: [URL]) {
        let fm = FileManager.default
        let musicDir = Track.musicDirectoryURL
        var importedCount = 0
        var skippedCount = 0

        for url in urls {
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer {
                if hasAccess { url.stopAccessingSecurityScopedResource() }
            }

            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true { continue }

            guard Track.isSupportedMediaFile(url) else {
                skippedCount += 1
                continue
            }

            let dest = uniqueDestinationURL(for: url.lastPathComponent, in: musicDir)
            do {
                try fm.copyItem(at: url, to: dest)
                importedCount += 1
            } catch {
                statusMessage = "Skipped \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }

        scanLibrary()
        if importedCount > 0 && skippedCount > 0 {
            statusMessage = "Added \(importedCount) file\(importedCount == 1 ? "" : "s") (skipped \(skippedCount) non-audio file\(skippedCount == 1 ? "" : "s"))."
        } else if importedCount > 0 {
            statusMessage = "Added \(importedCount) file\(importedCount == 1 ? "" : "s")."
        } else if skippedCount > 0 {
            statusMessage = "Skipped \(skippedCount) unsupported or non-audio file\(skippedCount == 1 ? "" : "s")."
        }
    }

    func deleteTrack(_ track: Track) {
        let wasCurrent = (currentTrack?.id == track.id)
        try? FileManager.default.removeItem(at: track.url)
        try? FileManager.default.removeItem(at: Track.coverFileURL(for: track.id))

        artworkMap.removeValue(forKey: track.id)
        durationMap.removeValue(forKey: track.id)
        coverAttempts.removeValue(forKey: track.id)
        saveCoverAttempts()

        coverFetchQueue.removeAll { $0 == track.id }
        queuedCoverIDs.remove(track.id)
        pendingCoverCount = coverFetchQueue.count

        tracks.removeAll { $0.id == track.id }
        shuffleQueue.removeAll { $0 == track.id }

        if tracks.isEmpty {
            stopPlayback()
            currentIndex = 0
        } else {
            currentIndex = min(currentIndex, max(0, shuffleQueue.count - 1))
            if wasCurrent {
                playCurrentIndex()
            }
        }
        saveState()
    }

    private func uniqueDestinationURL(for fileName: String, in directory: URL) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(fileName)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }

        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var counter = 1

        while fm.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(numbered)
            counter += 1
        }
        return candidate
    }

    // MARK: - Metadata & Zero-Effort Offline Cover Pipeline

    private func loadMetadata(for track: Track) {
        // 1. Check permanently cached offline cover first (instant)
        let cachedURL = Track.coverFileURL(for: track.id)
        if artworkMap[track.id] == nil,
           let cachedData = try? Data(contentsOf: cachedURL),
           let cachedImage = UIImage(data: cachedData) {
            artworkMap[track.id] = cachedImage
            if currentTrack?.id == track.id {
                updateNowPlayingInfo()
            }
        }

        // 2. Check sidecar image next to audio file in Documents/Music
        if artworkMap[track.id] == nil,
           let sidecarURL = Track.sidecarCoverURL(for: track.id),
           let sidecarData = try? Data(contentsOf: sidecarURL),
           let sidecarImage = UIImage(data: sidecarData) {
            artworkMap[track.id] = sidecarImage
            if currentTrack?.id == track.id {
                updateNowPlayingInfo()
            }
        }

        // 3. Read duration + embedded tags/artwork from AVURLAsset, then auto-fetch if still missing
        Task { [weak self] in
            let asset = AVURLAsset(url: track.url)
            var parsedDuration: Double?
            if let cmDuration = try? await asset.load(.duration) {
                let secs = cmDuration.seconds
                if secs.isFinite && secs > 0 {
                    parsedDuration = secs
                }
            }

            var embeddedTitle: String?
            var embeddedArtist: String?
            var embeddedImage: UIImage?

            do {
                let items = try await asset.load(.commonMetadata)
                let titleItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierTitle).first
                let artistItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtist).first
                let artworkItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first

                embeddedTitle = try? await titleItem?.load(.stringValue)
                embeddedArtist = try? await artistItem?.load(.stringValue)
                let artData = try? await artworkItem?.load(.dataValue)
                embeddedImage = artData.flatMap { UIImage(data: $0) }
            } catch {
                // Non-AVAsset formats (e.g., .ogg, .opus, .wma, .ape) keep parsed filename Title & Artist.
            }

            await MainActor.run {
                guard let self else { return }
                var changedCurrent = false

                if let secs = parsedDuration {
                    self.durationMap[track.id] = secs
                    if self.currentTrack?.id == track.id && self.duration <= 0 {
                        self.duration = secs
                        changedCurrent = true
                    }
                }

                if let idx = self.tracks.firstIndex(where: { $0.id == track.id }) {
                    let cleanEmbeddedTitle = embeddedTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let cleanEmbeddedArtist = embeddedArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let artistIsGeneric = cleanEmbeddedArtist.isEmpty ||
                        cleanEmbeddedArtist.lowercased() == "unknown artist" ||
                        cleanEmbeddedArtist.lowercased() == "local audio"

                    if !cleanEmbeddedTitle.isEmpty {
                        if artistIsGeneric && (cleanEmbeddedTitle.contains(" - ") || cleanEmbeddedTitle.contains(" – ") || cleanEmbeddedTitle.contains(" — ")) {
                            let split = Track.parseDisplayMetadata(from: cleanEmbeddedTitle, defaultArtist: self.tracks[idx].artist)
                            self.tracks[idx].title = split.title
                            self.tracks[idx].artist = split.artist
                        } else {
                            self.tracks[idx].title = cleanEmbeddedTitle
                            if !artistIsGeneric {
                                self.tracks[idx].artist = cleanEmbeddedArtist
                            }
                        }
                        if self.currentTrack?.id == track.id { changedCurrent = true }
                    } else if !artistIsGeneric {
                        self.tracks[idx].artist = cleanEmbeddedArtist
                        if self.currentTrack?.id == track.id { changedCurrent = true }
                    }
                }

                if let img = embeddedImage {
                    self.artworkMap[track.id] = img
                    if self.currentTrack?.id == track.id { changedCurrent = true }
                }

                if changedCurrent {
                    self.updateNowPlayingInfo()
                }

                if self.artworkMap[track.id] == nil {
                    self.enqueueCoverFetch(trackID: track.id, prioritize: self.currentTrack?.id == track.id)
                }
            }
        }
    }

    func retryMissingCovers() {
        coverAttempts.removeAll()
        saveCoverAttempts()
        coverFetchQueue.removeAll()
        queuedCoverIDs.removeAll()
        coverFetchTask?.cancel()
        coverFetchTask = nil

        let missingIDs = tracks.filter { artworkMap[$0.id] == nil }.map(\.id)
        for id in missingIDs {
            enqueueCoverFetch(trackID: id, prioritize: currentTrack?.id == id)
        }
        if missingIDs.isEmpty {
            statusMessage = "Every song already has cover art."
        }
    }

    private func enqueueCoverFetch(trackID: String, prioritize: Bool = false) {
        guard artworkMap[trackID] == nil else { return }

        // Skip tracks that genuinely returned no cover on MusicBrainz within the last 14 days
        if let lastMiss = coverAttempts[trackID],
           Date().timeIntervalSince1970 - lastMiss < coverRetryInterval {
            return
        }

        if queuedCoverIDs.contains(trackID) {
            if prioritize, let idx = coverFetchQueue.firstIndex(of: trackID), idx > 0 {
                coverFetchQueue.remove(at: idx)
                coverFetchQueue.insert(trackID, at: 0)
            }
            return
        }

        queuedCoverIDs.insert(trackID)
        if prioritize {
            coverFetchQueue.insert(trackID, at: 0)
        } else {
            coverFetchQueue.append(trackID)
        }

        pendingCoverCount = coverFetchQueue.count
        startCoverFetchLoopIfNeeded()
    }

    private func startCoverFetchLoopIfNeeded() {
        guard coverFetchTask == nil else { return }
        isFetchingCovers = true

        coverFetchTask = Task { [weak self] in
            var consecutiveNetworkErrors = 0

            while let self, !Task.isCancelled {
                let nextTrack: Track? = await MainActor.run {
                    guard !self.coverFetchQueue.isEmpty else { return nil }
                    let nextID = self.coverFetchQueue.removeFirst()
                    self.pendingCoverCount = self.coverFetchQueue.count
                    return self.trackMap[nextID]
                }

                guard let track = nextTrack else { break }

                let alreadyHasArt = await MainActor.run { self.artworkMap[track.id] != nil }
                if alreadyHasArt {
                    await MainActor.run { _ = self.queuedCoverIDs.remove(track.id) }
                    continue
                }

                let outcome = await CoverArtFetcher.shared.fetchAndCacheCover(for: track)

                await MainActor.run {
                    self.queuedCoverIDs.remove(track.id)
                    switch outcome {
                    case .found(let image):
                        consecutiveNetworkErrors = 0
                        self.coverAttempts.removeValue(forKey: track.id)
                        self.saveCoverAttempts()
                        self.artworkMap[track.id] = image
                        if self.currentTrack?.id == track.id {
                            self.updateNowPlayingInfo()
                        }
                    case .notFound:
                        consecutiveNetworkErrors = 0
                        self.coverAttempts[track.id] = Date().timeIntervalSince1970
                        self.saveCoverAttempts()
                    case .networkError:
                        consecutiveNetworkErrors += 1
                    }
                }

                // Stop quietly if offline so we don't waste battery/timeouts
                if consecutiveNetworkErrors >= 2 {
                    break
                }
            }

            await MainActor.run {
                guard let self else { return }
                self.coverFetchQueue.removeAll()
                self.queuedCoverIDs.removeAll()
                self.pendingCoverCount = 0
                self.isFetchingCovers = false
                self.coverFetchTask = nil
            }
        }
    }

    // MARK: - True Unbiased Shuffle (Fisher-Yates Deck)

    private func fisherYates(_ items: [String]) -> [String] {
        var deck = items
        guard deck.count > 1 else { return deck }
        var rng = SystemRandomNumberGenerator()
        for i in stride(from: deck.count - 1, through: 1, by: -1) {
            let j = Int.random(in: 0...i, using: &rng)
            deck.swapAt(i, j)
        }
        return deck
    }

    func dealNewShuffleAndPlay() {
        guard !tracks.isEmpty else { return }
        let avoidID = currentTrack?.id ?? lastPlayedID
        var newDeck = fisherYates(tracks.map(\.id))

        if newDeck.count > 1, let avoidID, newDeck.first == avoidID {
            var rng = SystemRandomNumberGenerator()
            let swapIndex = Int.random(in: 1..<newDeck.count, using: &rng)
            newDeck.swapAt(0, swapIndex)
        }

        shuffleQueue = newDeck
        currentIndex = 0
        playCurrentIndex()
        statusMessage = "New random deck dealt (\(shuffleQueue.count) tracks)."
    }

    func reshuffleRemaining() {
        guard tracks.count > 1, let current = currentTrack else { return }
        let others = tracks.map(\.id).filter { $0 != current.id }
        shuffleQueue = [current.id] + fisherYates(others)
        currentIndex = 0
        saveState()
        statusMessage = "Remaining \(others.count) tracks reshuffled."
    }

    // MARK: - Playback Controls

    func playTrackFromLibrary(_ track: Track) {
        if let idx = shuffleQueue.firstIndex(of: track.id) {
            currentIndex = idx
        } else {
            shuffleQueue.insert(track.id, at: min(currentIndex, shuffleQueue.count))
        }
        playCurrentIndex()
    }

    func jumpToQueueTrack(_ track: Track) {
        guard let idx = shuffleQueue.firstIndex(of: track.id) else { return }
        currentIndex = idx
        playCurrentIndex()
    }

    private func playCurrentIndex() {
        guard let track = currentTrack else { return }
        shouldResumeAfterInterruption = false
        isTransitioning = true
        hasPlaybackStartedForCurrentTrack = false
        playStartDate = Date()
        lastSeekDate = .distantPast
        didAdvanceForCurrentTrack = false
        vlcPlayer.stop()

        currentTime = 0
        duration = durationMap[track.id] ?? 0
        lastReportedDuration = -1
        lastPlayedID = track.id

        configureAudioSession()
        let media = VLCMedia(url: track.url)
        vlcPlayer.media = media
        vlcPlayer.play()

        isPlaying = true
        isTransitioning = false
        saveState()
        updateNowPlayingInfo()

        if artworkMap[track.id] == nil {
            enqueueCoverFetch(trackID: track.id, prioritize: true)
        }
    }

    func togglePlayPause() {
        if vlcPlayer.media == nil && !tracks.isEmpty {
            playCurrentIndex()
            return
        }
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        shouldResumeAfterInterruption = false
        vlcPlayer.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func resume() {
        shouldResumeAfterInterruption = false
        configureAudioSession()
        vlcPlayer.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func stopPlayback() {
        shouldResumeAfterInterruption = false
        isTransitioning = true
        hasPlaybackStartedForCurrentTrack = false
        vlcPlayer.stop()
        vlcPlayer.media = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        isTransitioning = false
        updateNowPlayingInfo()
    }

    func nextTrack() {
        guard !shuffleQueue.isEmpty else { return }
        if currentIndex + 1 < shuffleQueue.count {
            currentIndex += 1
            playCurrentIndex()
        } else {
            dealNewShuffleAndPlay()
        }
    }

    func previousTrack() {
        guard !shuffleQueue.isEmpty else { return }
        if currentTime > 3.0 {
            seek(to: 0)
            return
        }
        if currentIndex > 0 {
            currentIndex -= 1
            playCurrentIndex()
        } else {
            seek(to: 0)
        }
    }

    func seek(to seconds: Double) {
        guard duration > 0 else { return }
        let clamped = max(0, min(seconds, duration))
        let pos = Float(clamped / duration)
        lastSeekDate = Date()
        vlcPlayer.position = pos
        currentTime = clamped
        updateNowPlayingInfo()
    }

    private func handleTrackFinished() {
        guard !didAdvanceForCurrentTrack else { return }
        didAdvanceForCurrentTrack = true
        nextTrack()
    }

    // MARK: - Progress Polling & VLC Delegate

    private func startProgressTimer() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.syncPlaybackProgress()
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func syncPlaybackProgress() {
        guard !isSeeking else { return }
        let curTimeObj: VLCTime? = vlcPlayer.time
        let mediaObj: VLCMedia? = vlcPlayer.media
        let lenTimeObj: VLCTime? = mediaObj?.length

        let rawVlcTimeMs = curTimeObj?.intValue ?? 0
        let vlcTimeSec = rawVlcTimeMs > 0 ? Double(rawVlcTimeMs) / 1000.0 : 0
        let posValue = Double(vlcPlayer.position)
        let posSec = (posValue.isFinite && posValue > 0 && posValue <= 1.0 && duration > 0)
            ? posValue * duration
            : 0
        let curSec = vlcTimeSec > 0 ? vlcTimeSec : posSec

        let rawLenMs = lenTimeObj?.intValue ?? 0
        let lenSec = rawLenMs > 0 ? Double(rawLenMs) / 1000.0 : 0

        let state = vlcPlayer.state
        let elapsedSinceStart = Date().timeIntervalSince(playStartDate)
        let recentlySought = Date().timeIntervalSince(lastSeekDate) < 0.8

        if state == .playing || curSec > 0.2 {
            hasPlaybackStartedForCurrentTrack = true
        }

        var shouldUpdateNowPlaying = false

        if lenSec.isFinite && lenSec > 0 {
            if abs(lenSec - duration) > 0.5 || duration <= 0 {
                duration = lenSec
            }
            if let trackID = currentTrack?.id, durationMap[trackID] == nil {
                durationMap[trackID] = lenSec
            }
            if abs(lenSec - lastReportedDuration) > 0.5 {
                shouldUpdateNowPlaying = true
            }
        }

        if !recentlySought {
            if curSec > 0 {
                currentTime = min(curSec, duration > 0 ? duration : curSec)
            } else if isPlaying && state == .playing && duration > 0 {
                let estimated = lastReportedTime + Date().timeIntervalSince(lastReportedDate)
                currentTime = min(max(currentTime, estimated), duration)
            }
        }

        let playerIsPlaying = vlcPlayer.isPlaying
        let isStartingUp = !hasPlaybackStartedForCurrentTrack && elapsedSinceStart < 2.5
        if (!isStartingUp || playerIsPlaying) && playerIsPlaying != isPlaying && state != .opening && state != .buffering {
            isPlaying = playerIsPlaying
            shouldUpdateNowPlaying = true
        }

        if currentTrack?.id != lastReportedTrackID || isPlaying != lastReportedPlaying {
            shouldUpdateNowPlaying = true
        } else if isPlaying && duration > 0 && !recentlySought && curSec > 0.2 {
            let expectedElapsed = lastReportedTime + Date().timeIntervalSince(lastReportedDate)
            if abs(curSec - expectedElapsed) > 1.5 {
                shouldUpdateNowPlaying = true
            }
        }

        if shouldUpdateNowPlaying {
            updateNowPlayingInfo()
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTransitioning else { return }
            self.syncPlaybackProgress()
        }
    }

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTransitioning else { return }
            switch self.vlcPlayer.state {
            case .playing:
                self.hasPlaybackStartedForCurrentTrack = true
                let wasPaused = !self.isPlaying
                self.isPlaying = true
                self.syncPlaybackProgress()
                if wasPaused {
                    self.updateNowPlayingInfo()
                }
            case .paused:
                self.isPlaying = false
                self.updateNowPlayingInfo()
            case .ended:
                self.handleTrackFinished()
            case .stopped:
                let elapsedSinceStart = Date().timeIntervalSince(self.playStartDate)
                guard self.hasPlaybackStartedForCurrentTrack || elapsedSinceStart > 2.0 else {
                    return
                }
                if self.duration > 0 && self.currentTime >= self.duration - 2.0 {
                    self.handleTrackFinished()
                } else {
                    self.isPlaying = false
                    self.updateNowPlayingInfo()
                }
            case .error:
                self.isPlaying = false
                let name = self.currentTrack?.id ?? "this file"
                self.statusMessage = "Unable to decode \"\(name)\"."
                self.updateNowPlayingInfo()
            default:
                break
            }
        }
    }
}
