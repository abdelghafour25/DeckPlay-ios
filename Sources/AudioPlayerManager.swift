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

private enum ActiveEngine {
    case none
    case avFoundation
    case vlc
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

    // Hybrid playback: native AVPlayer first, fresh VLCMediaPlayer fallback per track.
    private let nativeExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "aiff", "aif", "caf", "alac", "flac", "mp4", "m4v", "mov"
    ]
    private var activeEngine: ActiveEngine = .none
    private var avPlayer: AVPlayer?
    private var avItemStatusObs: NSKeyValueObservation?
    private var avEndObserver: NSObjectProtocol?
    private var avFailObserver: NSObjectProtocol?
    private var vlcPlayer: VLCMediaPlayer?

    private var playbackGeneration: Int = 0
    private var didTryVLCFallbackForCurrentTrack = false
    private var progressTimer: Timer?
    private var playStartDate: Date = .distantPast
    private var lastSeekDate: Date = .distantPast
    private var didAdvanceForCurrentTrack = false
    private var shouldResumeAfterInterruption = false
    private var lastPlayedID: String?

    private let stateKey = "deckplay_deck_state_v1"
    // Bumped to v2 to automatically clear old 14-day false misses from MusicBrainz 503s.
    private let coverAttemptsKey = "deckplay_cover_attempts_v2"
    private let durationsKey = "deckplay_durations_v1"
    private let coverRetryInterval: TimeInterval = 86_400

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
    private var coverLoopGeneration: Int = 0
    private var metadataTask: Task<Void, Never>?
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
        loadPersistedCaches()
        configureAudioSession()
        configureAudioSessionObservers()
        configureRemoteCommands()
        loadStateAndScan()
        startProgressTimer()
    }

    deinit {
        metadataTask?.cancel()
        coverFetchTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        progressTimer?.invalidate()
        avItemStatusObs?.invalidate()
        if let obs = avEndObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = avFailObserver { NotificationCenter.default.removeObserver(obs) }
        avPlayer?.pause()
        vlcPlayer?.delegate = nil
        vlcPlayer?.stop()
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
            statusMessage = "Audio session error: \(error.localizedDescription)"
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
                if self.isPlaying {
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
                    if self.isPlaying {
                        self.pause()
                    }
                } else {
                    let wasPlaying = self.isPlaying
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

        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }

        let displayArtwork = artworkMap[track.id] ?? fallbackLockScreenArtwork
        if displayArtwork.size.width > 0 && displayArtwork.size.height > 0 {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: displayArtwork.size) { _ in displayArtwork }
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        lastReportedTrackID = track.id
        lastReportedDuration = duration
        lastReportedTime = currentTime
        lastReportedDate = Date()
        lastReportedPlaying = isPlaying
    }

    // MARK: - Persistence Helpers

    private func loadPersistedCaches() {
        if let dict = UserDefaults.standard.dictionary(forKey: coverAttemptsKey) as? [String: Double] {
            coverAttempts = dict
        }
        if let savedDurs = UserDefaults.standard.dictionary(forKey: durationsKey) as? [String: Double] {
            durationMap = savedDurs.filter { $0.value.isFinite && $0.value > 0 }
        }
    }

    private func saveCoverAttempts() {
        UserDefaults.standard.set(coverAttempts, forKey: coverAttemptsKey)
    }

    private func saveDurations() {
        UserDefaults.standard.set(durationMap, forKey: durationsKey)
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

        if let topItems = try? fm.contentsOfDirectory(
            at: rootDocs,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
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
        saveDurations()

        let existingMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let updatedTracks = fileNames.map { existingMap[$0] ?? Track.fallback(forFileName: $0) }
        tracks = updatedTracks

        reconcileQueueWithLibrary()

        // Load locally cached covers immediately without hitting disk/network decoders in parallel.
        for track in updatedTracks where artworkMap[track.id] == nil {
            let cachedURL = Track.coverFileURL(for: track.id)
            if let data = try? Data(contentsOf: cachedURL), let img = UIImage(data: data) {
                artworkMap[track.id] = img
                continue
            }
            if let sidecarURL = Track.sidecarCoverURL(for: track.id),
               let data = try? Data(contentsOf: sidecarURL),
               let img = UIImage(data: data) {
                artworkMap[track.id] = img
            }
        }

        if let cur = currentTrack {
            duration = durationMap[cur.id] ?? duration
            updateNowPlayingInfo()
        }

        startSequentialMetadataScan(for: updatedTracks)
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
        saveDurations()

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

    // MARK: - Sequential Precise Metadata & Resilient Cover Pipeline

    private func startSequentialMetadataScan(for allTracks: [Track]) {
        metadataTask?.cancel()

        // Put the active track first so its duration & tags resolve immediately.
        let currentID = currentTrack?.id
        let ordered = allTracks.sorted { a, b in
            if a.id == currentID { return true }
            if b.id == currentID { return false }
            return false
        }

        let nativeExts = nativeExtensions
        metadataTask = Task { [weak self] in
            var unsavedDurationUpdates = 0

            for track in ordered {
                if Task.isCancelled { break }

                let ext = track.fileExtension.lowercased()
                let isNative = nativeExts.contains(ext)

                var parsedDuration: Double?
                var embeddedTitle: String?
                var embeddedArtist: String?
                var embeddedArtData: Data?

                if isNative {
                    // PreferPreciseDurationAndTimingKey avoids rough VBR bitrate estimates on MP3s.
                    let asset = AVURLAsset(
                        url: track.url,
                        options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
                    )

                    if let cmDuration = try? await asset.load(.duration) {
                        let secs = cmDuration.seconds
                        if secs.isFinite && secs > 0 {
                            parsedDuration = secs
                        }
                    }

                    if let items = try? await asset.load(.commonMetadata) {
                        let titleItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierTitle).first
                        let artistItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtist).first
                        let artworkItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first

                        embeddedTitle = try? await titleItem?.load(.stringValue)
                        embeddedArtist = try? await artistItem?.load(.stringValue)
                        embeddedArtData = try? await artworkItem?.load(.dataValue)
                    }
                }

                let finalDuration = parsedDuration
                let finalTitle = embeddedTitle
                let finalArtist = embeddedArtist
                let finalArtData = embeddedArtData
                let trackID = track.id

                let updatedDuration = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    var didUpdateDur = false
                    var changedCurrent = false

                    if let secs = finalDuration {
                        let existing = self.durationMap[trackID]
                        if existing == nil || abs((existing ?? 0) - secs) > 1.0 {
                            self.durationMap[trackID] = secs
                            didUpdateDur = true
                        }
                        if self.currentTrack?.id == trackID && abs(self.duration - secs) > 1.0 {
                            self.duration = secs
                            changedCurrent = true
                        }
                    }

                    if let idx = self.tracks.firstIndex(where: { $0.id == trackID }) {
                        let cleanTitle = finalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let cleanArtist = finalArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let artistIsGeneric = cleanArtist.isEmpty ||
                            cleanArtist.lowercased() == "unknown artist" ||
                            cleanArtist.lowercased() == "local audio"

                        if !cleanTitle.isEmpty {
                            if artistIsGeneric && (cleanTitle.contains(" - ") || cleanTitle.contains(" – ") || cleanTitle.contains(" — ")) {
                                let split = Track.parseDisplayMetadata(from: cleanTitle, defaultArtist: self.tracks[idx].artist)
                                self.tracks[idx].title = split.title
                                self.tracks[idx].artist = split.artist
                            } else {
                                self.tracks[idx].title = cleanTitle
                                if !artistIsGeneric {
                                    self.tracks[idx].artist = cleanArtist
                                }
                            }
                            if self.currentTrack?.id == trackID { changedCurrent = true }
                        } else if !artistIsGeneric {
                            self.tracks[idx].artist = cleanArtist
                            if self.currentTrack?.id == trackID { changedCurrent = true }
                        }
                    }

                    if let artData = finalArtData,
                       self.artworkMap[trackID] == nil,
                       let img = UIImage(data: artData) {
                        self.artworkMap[trackID] = img
                        if self.currentTrack?.id == trackID { changedCurrent = true }
                    }

                    if changedCurrent {
                        self.updateNowPlayingInfo()
                    }

                    if self.artworkMap[trackID] == nil {
                        self.enqueueCoverFetch(trackID: trackID, prioritize: self.currentTrack?.id == trackID)
                    }

                    return didUpdateDur
                }

                if updatedDuration {
                    unsavedDurationUpdates += 1
                    if unsavedDurationUpdates >= 10 {
                        await MainActor.run { [weak self] in self?.saveDurations() }
                        unsavedDurationUpdates = 0
                    }
                }

                await Task.yield()
            }

            if unsavedDurationUpdates > 0 {
                await MainActor.run { [weak self] in self?.saveDurations() }
            }
        }
    }

    func retryMissingCovers() {
        coverAttempts.removeAll()
        saveCoverAttempts()
        coverFetchQueue.removeAll()
        queuedCoverIDs.removeAll()
        coverLoopGeneration &+= 1
        coverFetchTask?.cancel()
        coverFetchTask = nil
        isFetchingCovers = false

        let missingIDs = tracks.filter { artworkMap[$0.id] == nil }.map(\.id)
        for id in missingIDs {
            enqueueCoverFetch(trackID: id, prioritize: currentTrack?.id == id)
        }
        if missingIDs.isEmpty {
            statusMessage = "Every song already has cover art."
        } else {
            statusMessage = "Fetching \(missingIDs.count) missing covers in the background."
        }
    }

    private func enqueueCoverFetch(trackID: String, prioritize: Bool = false) {
        guard artworkMap[trackID] == nil else { return }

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
        coverLoopGeneration &+= 1
        let loopGen = coverLoopGeneration
        isFetchingCovers = true

        coverFetchTask = Task { [weak self] in
            var consecutiveErrors = 0
            var consecutiveRateLimits = 0
            var pausedReason: String?

            while !Task.isCancelled {
                guard let self else { break }

                let nextPayload: (id: String, title: String, artist: String, destURL: URL)? = await MainActor.run {
                    guard !self.coverFetchQueue.isEmpty else { return nil }
                    let nextID = self.coverFetchQueue.removeFirst()
                    self.pendingCoverCount = self.coverFetchQueue.count
                    guard self.artworkMap[nextID] == nil, let track = self.trackMap[nextID] else {
                        self.queuedCoverIDs.remove(nextID)
                        return ("", "", "", URL(fileURLWithPath: "/"))
                    }
                    return (track.id, track.title, track.artist, Track.coverFileURL(for: track.id))
                }

                guard let payload = nextPayload else { break }
                if payload.id.isEmpty { continue }

                let outcome = await CoverArtFetcher.shared.fetchAndCacheCover(
                    title: payload.title,
                    artist: payload.artist,
                    destinationURL: payload.destURL
                )

                if Task.isCancelled { break }

                switch outcome {
                case .found(let data):
                    consecutiveErrors = 0
                    consecutiveRateLimits = 0
                    await MainActor.run {
                        self.queuedCoverIDs.remove(payload.id)
                        self.coverAttempts.removeValue(forKey: payload.id)
                        self.saveCoverAttempts()
                        if let img = UIImage(data: data) {
                            self.artworkMap[payload.id] = img
                            if self.currentTrack?.id == payload.id {
                                self.updateNowPlayingInfo()
                            }
                        }
                    }

                case .notFound:
                    consecutiveErrors = 0
                    consecutiveRateLimits = 0
                    await MainActor.run {
                        self.queuedCoverIDs.remove(payload.id)
                        self.coverAttempts[payload.id] = Date().timeIntervalSince1970
                        self.saveCoverAttempts()
                    }

                case .rateLimited:
                    consecutiveRateLimits += 1
                    await MainActor.run {
                        self.coverFetchQueue.insert(payload.id, at: 0)
                        self.pendingCoverCount = self.coverFetchQueue.count
                    }
                    if consecutiveRateLimits >= 5 {
                        pausedReason = "Cover art paused (API rate limit). Tap ••• → Fetch Missing Covers in a few minutes to continue."
                        break
                    }
                    try? await Task.sleep(nanoseconds: 15_000_000_000)

                case .networkError:
                    consecutiveErrors += 1
                    await MainActor.run {
                        self.queuedCoverIDs.remove(payload.id)
                    }
                    if consecutiveErrors >= 4 {
                        pausedReason = "Cover art paused (connection issue). Tap ••• → Fetch Missing Covers when online."
                        break
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }

                if pausedReason != nil { break }
            }

            let finalReason = pausedReason
            await MainActor.run { [weak self] in
                guard let self, self.coverLoopGeneration == loopGen else { return }
                if finalReason == nil {
                    self.coverFetchQueue.removeAll()
                    self.queuedCoverIDs.removeAll()
                }
                self.pendingCoverCount = self.coverFetchQueue.count
                self.isFetchingCovers = false
                self.coverFetchTask = nil
                if let msg = finalReason {
                    self.statusMessage = msg
                }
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

    // MARK: - Playback Controls (Hybrid AVPlayer + Fresh VLCKit Fallback)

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

    private func teardownPlayers() {
        avItemStatusObs?.invalidate()
        avItemStatusObs = nil

        if let obs = avEndObserver {
            NotificationCenter.default.removeObserver(obs)
            avEndObserver = nil
        }
        if let obs = avFailObserver {
            NotificationCenter.default.removeObserver(obs)
            avFailObserver = nil
        }

        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil

        if let oldVLC = vlcPlayer {
            oldVLC.delegate = nil
            oldVLC.stop()
            oldVLC.media = nil
            vlcPlayer = nil
        }

        activeEngine = .none
    }

    private func playCurrentIndex() {
        guard let track = currentTrack else { return }

        guard FileManager.default.fileExists(atPath: track.url.path) else {
            teardownPlayers()
            isPlaying = false
            statusMessage = "File not found on disk: \"\(track.id)\". Try Library → ••• → Rescan Library."
            updateNowPlayingInfo()
            return
        }

        shouldResumeAfterInterruption = false
        didAdvanceForCurrentTrack = false
        didTryVLCFallbackForCurrentTrack = false
        playStartDate = Date()
        lastSeekDate = .distantPast
        playbackGeneration &+= 1
        let gen = playbackGeneration

        teardownPlayers()

        currentTime = 0
        duration = durationMap[track.id] ?? 0
        lastReportedDuration = -1
        lastPlayedID = track.id

        configureAudioSession()

        let ext = track.fileExtension.lowercased()
        if nativeExtensions.contains(ext) {
            startWithAVPlayer(track: track, generation: gen)
        } else {
            startWithVLC(track: track, generation: gen)
        }

        saveState()
        updateNowPlayingInfo()

        if artworkMap[track.id] == nil {
            enqueueCoverFetch(trackID: track.id, prioritize: true)
        }
    }

    private func startWithAVPlayer(track: Track, generation gen: Int) {
        let asset = AVURLAsset(
            url: track.url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false

        avItemStatusObs = item.observe(\.status, options: [.new, .initial]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let secs = observedItem.duration.seconds
            let errText = observedItem.error?.localizedDescription

            DispatchQueue.main.async {
                guard let self, self.playbackGeneration == gen else { return }
                switch status {
                case .readyToPlay:
                    if secs.isFinite && secs > 0 {
                        self.recordVerifiedDuration(secs, for: track.id)
                    }
                    self.updateNowPlayingInfo()
                case .failed:
                    if !self.didTryVLCFallbackForCurrentTrack {
                        self.didTryVLCFallbackForCurrentTrack = true
                        self.teardownPlayers()
                        self.startWithVLC(track: track, generation: gen)
                    } else {
                        self.isPlaying = false
                        self.statusMessage = "Unable to play \"\(track.id)\": \(errText ?? "unsupported format")"
                        self.updateNowPlayingInfo()
                    }
                default:
                    break
                }
            }
        }

        avEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.playbackGeneration == gen else { return }
            self.handleTrackFinished()
        }

        avFailObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] note in
            guard let self, self.playbackGeneration == gen else { return }
            if !self.didTryVLCFallbackForCurrentTrack {
                self.didTryVLCFallbackForCurrentTrack = true
                self.teardownPlayers()
                self.startWithVLC(track: track, generation: gen)
            } else {
                self.isPlaying = false
                let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                self.statusMessage = "Playback stopped for \"\(track.id)\": \(err ?? "decode error")"
                self.updateNowPlayingInfo()
            }
        }

        avPlayer = player
        activeEngine = .avFoundation
        player.play()
        isPlaying = true
    }

    private func startWithVLC(track: Track, generation gen: Int) {
        guard playbackGeneration == gen else { return }

        // Always use a fresh VLCMediaPlayer instance per track to avoid recycled player state bugs.
        let player = VLCMediaPlayer()
        player.delegate = self
        player.media = VLCMedia(path: track.url.path)

        vlcPlayer = player
        activeEngine = .vlc
        didTryVLCFallbackForCurrentTrack = true
        player.play()
        isPlaying = true
    }

    private func recordVerifiedDuration(_ secs: Double, for trackID: String) {
        guard secs.isFinite && secs > 0 else { return }
        let existing = durationMap[trackID]
        if existing == nil || abs((existing ?? 0) - secs) > 1.0 {
            durationMap[trackID] = secs
            saveDurations()
        }
        if currentTrack?.id == trackID && abs(duration - secs) > 0.5 {
            duration = secs
        }
    }

    func togglePlayPause() {
        if activeEngine == .none && !tracks.isEmpty {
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
        switch activeEngine {
        case .avFoundation:
            avPlayer?.pause()
        case .vlc:
            vlcPlayer?.pause()
        case .none:
            break
        }
        isPlaying = false
        updateNowPlayingInfo()
    }

    func resume() {
        guard activeEngine != .none else {
            if !tracks.isEmpty { playCurrentIndex() }
            return
        }
        shouldResumeAfterInterruption = false
        configureAudioSession()
        switch activeEngine {
        case .avFoundation:
            avPlayer?.play()
        case .vlc:
            vlcPlayer?.play()
        case .none:
            break
        }
        isPlaying = true
        updateNowPlayingInfo()
    }

    func stopPlayback() {
        shouldResumeAfterInterruption = false
        playbackGeneration &+= 1
        teardownPlayers()
        isPlaying = false
        currentTime = 0
        duration = 0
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
        lastSeekDate = Date()

        switch activeEngine {
        case .avFoundation:
            let target = CMTime(seconds: clamped, preferredTimescale: 600)
            avPlayer?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        case .vlc:
            vlcPlayer?.position = Float(clamped / duration)
        case .none:
            break
        }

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
        guard !isSeeking, activeEngine != .none else { return }
        let elapsedSinceStart = Date().timeIntervalSince(playStartDate)
        let recentlySought = Date().timeIntervalSince(lastSeekDate) < 0.8
        var shouldUpdateNowPlaying = false

        switch activeEngine {
        case .avFoundation:
            guard let player = avPlayer, let item = player.currentItem else { return }
            let curSec = player.currentTime().seconds
            let lenSec = item.duration.seconds

            if lenSec.isFinite && lenSec > 0, let tid = currentTrack?.id {
                let prev = duration
                recordVerifiedDuration(lenSec, for: tid)
                if abs(lenSec - prev) > 0.5 || abs(lenSec - lastReportedDuration) > 0.5 {
                    shouldUpdateNowPlaying = true
                }
            }

            if !recentlySought && curSec.isFinite && curSec >= 0 {
                currentTime = duration > 0 ? min(curSec, duration) : curSec
            }

            let ratePlaying = player.rate > 0
            if elapsedSinceStart > 1.5 && ratePlaying != isPlaying {
                isPlaying = ratePlaying
                shouldUpdateNowPlaying = true
            }

            if shouldUpdateNowPlaying || currentTrack?.id != lastReportedTrackID || isPlaying != lastReportedPlaying {
                updateNowPlayingInfo()
            }

        case .vlc:
            guard let player = vlcPlayer else { return }
            let rawVlcTimeMs = player.time.intValue
            let vlcTimeSec = rawVlcTimeMs > 0 ? Double(rawVlcTimeMs) / 1000.0 : 0
            let posValue = Double(player.position)
            let posSec = (posValue.isFinite && posValue > 0 && posValue <= 1.0 && duration > 0)
                ? posValue * duration
                : 0
            let curSec = vlcTimeSec > 0 ? vlcTimeSec : posSec

            let rawLenMs = player.media?.length.intValue ?? 0
            let lenSec = rawLenMs > 0 ? Double(rawLenMs) / 1000.0 : 0
            let state = player.state

            if lenSec.isFinite && lenSec > 0, let tid = currentTrack?.id {
                let prev = duration
                recordVerifiedDuration(lenSec, for: tid)
                if abs(lenSec - prev) > 0.5 || abs(lenSec - lastReportedDuration) > 0.5 {
                    shouldUpdateNowPlaying = true
                }
            }

            if !recentlySought {
                if curSec > 0 {
                    currentTime = duration > 0 ? min(curSec, duration) : curSec
                } else if isPlaying && state == .playing && duration > 0 {
                    let estimated = lastReportedTime + Date().timeIntervalSince(lastReportedDate)
                    currentTime = min(max(currentTime, estimated), duration)
                }
            }

            let playerIsPlaying = player.isPlaying
            let isStartingUp = elapsedSinceStart < 2.5
            if !isStartingUp && playerIsPlaying != isPlaying && state != .opening && state != .buffering {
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

        case .none:
            break
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        guard let sender = aNotification.object as? VLCMediaPlayer else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeEngine == .vlc, sender === self.vlcPlayer else { return }
            self.syncPlaybackProgress()
        }
    }

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        guard let sender = aNotification.object as? VLCMediaPlayer else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeEngine == .vlc, sender === self.vlcPlayer else { return }
            switch sender.state {
            case .playing:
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
                guard elapsedSinceStart > 2.0 else { return }
                if self.duration > 0 && self.currentTime >= self.duration - 2.0 {
                    self.handleTrackFinished()
                } else {
                    self.isPlaying = false
                    self.updateNowPlayingInfo()
                }
            case .error:
                self.isPlaying = false
                let name = self.currentTrack?.id ?? "this file"
                self.statusMessage = "Unable to decode \"\(name)\" (VLC error)."
                self.updateNowPlayingInfo()
            default:
                break
            }
        }
    }
}
