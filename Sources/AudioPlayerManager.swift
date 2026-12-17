import Foundation
import SwiftUI
import Combine
import AVFoundation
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
    @Published var statusMessage: String?

    private let vlcPlayer = VLCMediaPlayer()
    private var progressTimer: Timer?
    private var isTransitioning = false
    private var didAdvanceForCurrentTrack = false
    private var lastPlayedID: String?
    private let stateKey = "deckplay_deck_state_v1"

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
        configureAudioSession()
        configureRemoteCommands()
        loadStateAndScan()
        startProgressTimer()
    }

    deinit {
        progressTimer?.invalidate()
        vlcPlayer.stop()
    }

    // MARK: - Audio Session & Lock Screen / AirPods Controls

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            statusMessage = "Audio session warning: \(error.localizedDescription)"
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
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPMediaItemPropertyPlaybackDuration: max(duration, 0),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]

        if let artwork = artworkMap[track.id] {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - Library Scanning & Importing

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

    func scanLibrary() {
        let fm = FileManager.default
        let musicDir = Track.musicDirectoryURL
        let rootDocs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // Move any audio files dropped into top-level Documents (Files app) into Documents/Music
        if let topItems = try? fm.contentsOfDirectory(at: rootDocs, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for item in topItems {
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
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
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map(\.lastPathComponent)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        let existingMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let updatedTracks = fileNames.map { existingMap[$0] ?? Track.fallback(forFileName: $0) }
        tracks = updatedTracks

        reconcileQueueWithLibrary()

        for track in updatedTracks where artworkMap[track.id] == nil {
            loadMetadata(for: track)
        }
    }

    private func reconcileQueueWithLibrary() {
        let validIDs = Set(tracks.map(\.id))

        let currentIDBeforeFilter: String? = shuffleQueue.indices.contains(currentIndex)
            ? shuffleQueue[currentIndex]
            : nil

        // Remove deleted files from the deck
        shuffleQueue = shuffleQueue.filter { validIDs.contains($0) }

        // Deduplicate while preserving order
        var seen = Set<String>()
        shuffleQueue = shuffleQueue.filter { seen.insert($0).inserted }

        // Restore currentIndex safely
        if let cid = currentIDBeforeFilter, let newIdx = shuffleQueue.firstIndex(of: cid) {
            currentIndex = newIdx
        } else if shuffleQueue.isEmpty {
            currentIndex = 0
        } else {
            currentIndex = min(currentIndex, shuffleQueue.count - 1)
        }

        // Insert newly added tracks at random slots in the unplayed portion of the deck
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

        for url in urls {
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer {
                if hasAccess { url.stopAccessingSecurityScopedResource() }
            }

            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true { continue }

            let dest = uniqueDestinationURL(for: url.lastPathComponent, in: musicDir)
            do {
                try fm.copyItem(at: url, to: dest)
                importedCount += 1
            } catch {
                statusMessage = "Skipped \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }

        scanLibrary()
        if importedCount > 0 {
            statusMessage = "Added \(importedCount) file\(importedCount == 1 ? "" : "s")."
        }
    }

    func deleteTrack(_ track: Track) {
        let wasCurrent = (currentTrack?.id == track.id)
        try? FileManager.default.removeItem(at: track.url)
        artworkMap.removeValue(forKey: track.id)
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

    private func loadMetadata(for track: Track) {
        Task { [weak self] in
            let asset = AVURLAsset(url: track.url)
            do {
                let items = try await asset.load(.commonMetadata)
                let titleItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierTitle).first
                let artistItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtist).first
                let artworkItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first

                let parsedTitle = try? await titleItem?.load(.stringValue)
                let parsedArtist = try? await artistItem?.load(.stringValue)
                let artData = try? await artworkItem?.load(.dataValue)
                let parsedImage = artData.flatMap { UIImage(data: $0) }

                await MainActor.run {
                    guard let self else { return }
                    if let idx = self.tracks.firstIndex(where: { $0.id == track.id }) {
                        if let t = parsedTitle, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.tracks[idx].title = t
                        }
                        if let a = parsedArtist, !a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.tracks[idx].artist = a
                        }
                    }
                    if let img = parsedImage {
                        self.artworkMap[track.id] = img
                    }
                    if self.currentTrack?.id == track.id {
                        self.updateNowPlayingInfo()
                    }
                }
            } catch {
                // Non-AVAsset containers (e.g., .ogg, .opus, .wma, .ape) gracefully keep filename info.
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

    /// Deals a brand-new full random deck and never places the current/last song first.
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

    /// Keeps the current track playing and randomizes every other song behind it.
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
        isTransitioning = true
        didAdvanceForCurrentTrack = false
        vlcPlayer.stop()

        currentTime = 0
        duration = 0
        lastPlayedID = track.id

        configureAudioSession()
        let media = VLCMedia(url: track.url)
        vlcPlayer.media = media
        vlcPlayer.play()

        isPlaying = true
        isTransitioning = false
        saveState()
        updateNowPlayingInfo()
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
        vlcPlayer.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func resume() {
        configureAudioSession()
        vlcPlayer.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func stopPlayback() {
        isTransitioning = true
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
            // Deck complete: deal a completely fresh unbiased cycle.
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
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, !self.isSeeking else { return }
            let curTimeObj: VLCTime? = self.vlcPlayer.time
            let mediaObj: VLCMedia? = self.vlcPlayer.media
            let lenTimeObj: VLCTime? = mediaObj?.length

            let curSec = Double(curTimeObj?.intValue ?? 0) / 1000.0
            let lenSec = Double(lenTimeObj?.intValue ?? 0) / 1000.0

            if lenSec > 0 {
                self.duration = lenSec
            }
            if curSec >= 0 {
                self.currentTime = min(curSec, self.duration > 0 ? self.duration : curSec)
            }
            if self.vlcPlayer.isPlaying != self.isPlaying && self.vlcPlayer.state != .opening && self.vlcPlayer.state != .buffering {
                self.isPlaying = self.vlcPlayer.isPlaying
                self.updateNowPlayingInfo()
            }
        }
    }

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTransitioning else { return }
            switch self.vlcPlayer.state {
            case .playing:
                self.isPlaying = true
                self.updateNowPlayingInfo()
            case .paused:
                self.isPlaying = false
                self.updateNowPlayingInfo()
            case .ended:
                self.handleTrackFinished()
            case .stopped:
                if self.duration > 0 && self.currentTime >= self.duration - 2.0 {
                    self.handleTrackFinished()
                } else {
                    self.isPlaying = false
                    self.updateNowPlayingInfo()
                }
            case .error:
                self.isPlaying = false
                self.statusMessage = "Unable to decode this file."
                self.updateNowPlayingInfo()
            default:
                break
            }
        }
    }
}
