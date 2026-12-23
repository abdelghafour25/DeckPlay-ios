import Foundation
import SwiftUI
import UIKit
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
    case avAudioPlayer
    case avFoundation
    case vlc
}

private enum DurationSource: Int {
    case vlc = 1
    case avPlayer = 2
    case avAudioPlayer = 3
    case preciseAsset = 4
    case avAudioFile = 5
    case packetScan = 6
    case mpegFrameScan = 7
}

private enum ExactDurationScanner {
    private static let mpegExtensions: Set<String> = ["mp3", "mp2", "mp1", "mpa"]
    private static let losslessExtensions: Set<String> = ["flac", "wav", "wave", "aiff", "aif", "aifc", "caf", "alac"]

    private static let bitrateV1L1 = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0]
    private static let bitrateV1L2 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0]
    private static let bitrateV1L3 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
    private static let bitrateV2L1 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0]
    private static let bitrateV2L23 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]

    private static let srV1 = [44100, 48000, 32000, 0]
    private static let srV2 = [22050, 24000, 16000, 0]
    private static let srV25 = [11025, 12000, 8000, 0]

    private static let id3Bytes: [UInt8] = [0x49, 0x44, 0x33]
    private static let xingBytes: [UInt8] = [0x58, 0x69, 0x6E, 0x67]
    private static let infoBytes: [UInt8] = [0x49, 0x6E, 0x66, 0x6F]
    private static let vbriBytes: [UInt8] = [0x56, 0x42, 0x52, 0x49]
    private static let tagBytes: [UInt8] = [0x54, 0x41, 0x47]
    private static let apeBytes: [UInt8] = [0x41, 0x50, 0x45, 0x54, 0x41, 0x47, 0x45, 0x58]
    private static let lyricsBytes: [UInt8] = [0x4C, 0x59, 0x52, 0x49, 0x43, 0x53, 0x42, 0x45, 0x47, 0x49, 0x4E]

    private struct MPEGFrameHeader {
        let versionBits: Int
        let layerBits: Int
        let sampleRate: Int
        let samplesPerFrame: Int
        let frameLength: Int
        let channelMode: Int
    }

    private static func isValid(_ secs: Double) -> Bool {
        secs.isFinite && secs >= 1.0 && secs < 43_200.0
    }

    static func measureDuration(
        for url: URL,
        fileExtension ext: String,
        isAudioOnly: Bool
    ) async -> (seconds: Double, source: DurationSource)? {
        if mpegExtensions.contains(ext),
           let mpegSecs = scanMPEGFrameDuration(url: url),
           isValid(mpegSecs) {
            return (mpegSecs, .mpegFrameScan)
        }

        if losslessExtensions.contains(ext),
           let audioFileSecs = scanAVAudioFileDuration(url: url),
           isValid(audioFileSecs) {
            return (audioFileSecs, .avAudioFile)
        }

        if let packetSecs = await scanCompressedPacketDuration(url: url),
           isValid(packetSecs) {
            return (packetSecs, .packetScan)
        }

        if isAudioOnly,
           let audioFileSecs = scanAVAudioFileDuration(url: url),
           isValid(audioFileSecs) {
            return (audioFileSecs, .avAudioFile)
        }

        // Last resort: isolated precise AVURLAsset (never reused by playback AVPlayer).
        let preciseAsset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        if let cmDuration = try? await preciseAsset.load(.duration), cmDuration.isNumeric {
            let secs = cmDuration.seconds
            if isValid(secs) {
                return (secs, .preciseAsset)
            }
        }

        return nil
    }

    private static func scanAVAudioFileDuration(url: URL) -> Double? {
        guard let audioFile = try? AVAudioFile(forReading: url) else { return nil }
        let sampleRate = audioFile.fileFormat.sampleRate
        guard sampleRate > 0 && audioFile.length > 0 else { return nil }
        let secs = Double(audioFile.length) / sampleRate
        return isValid(secs) ? secs : nil
    }

    private static func scanCompressedPacketDuration(url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)

        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let audioTrack = tracks.first,
              let reader = try? AVAssetReader(asset: asset) else {
            return nil
        }

        // outputSettings: nil walks compressed packet headers only (fast, no PCM decode).
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
        output.alwaysCopiesSampleData = false

        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var totalPackets = 0
        var validDurationPackets = 0
        var summedDuration = 0.0
        var minPTS = Double.infinity
        var maxEndTime = 0.0

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                return nil
            }

            let keepGoing = autoreleasepool { () -> Bool in
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return false }

                let sampleDuration = CMSampleBufferGetDuration(sampleBuffer)
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                totalPackets += 1

                let validDur = (sampleDuration.isNumeric && sampleDuration.seconds.isFinite && sampleDuration.seconds > 0)
                    ? sampleDuration.seconds
                    : 0
                if validDur > 0 {
                    validDurationPackets += 1
                    summedDuration += validDur
                }

                if pts.isNumeric && pts.seconds.isFinite {
                    minPTS = min(minPTS, pts.seconds)
                    maxEndTime = max(maxEndTime, pts.seconds + validDur)
                }

                return true
            }

            if !keepGoing { break }
        }

        guard reader.status == .completed else { return nil }

        if totalPackets > 0 && validDurationPackets == totalPackets && isValid(summedDuration) {
            return summedDuration
        }

        if maxEndTime > 0 {
            let effectiveStart = (minPTS.isFinite && minPTS > 0) ? minPTS : 0
            let span = maxEndTime - effectiveStart
            if isValid(span) {
                return span
            }
        }

        return nil
    }

    private static func scanMPEGFrameDuration(url: URL) -> Double? {
        guard let fileSize = Track.fileSizeBytes(at: url),
              fileSize > 0,
              fileSize <= 250_000_000,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }

        return data.withUnsafeBytes { rawBuffer -> Double? in
            guard let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let totalCount = rawBuffer.count
            let end = trimTrailingTags(ptr: ptr, count: totalCount)
            var pos = skipLeadingID3v2(ptr: ptr, start: 0, end: end)

            // Require 3 consecutive matching frames to lock onto genuine audio past cover/padding bytes.
            var startPos: Int?
            let scanLimit = min(end, pos + 256 * 1024)
            while pos + 4 <= scanLimit {
                if let h1 = parseMPEGHeader(ptr: ptr, pos: pos, end: end) {
                    let p2 = pos + h1.frameLength
                    if let h2 = parseMPEGHeader(ptr: ptr, pos: p2, end: end),
                       h2.versionBits == h1.versionBits,
                       h2.layerBits == h1.layerBits,
                       h2.sampleRate == h1.sampleRate {
                        let p3 = p2 + h2.frameLength
                        if let h3 = parseMPEGHeader(ptr: ptr, pos: p3, end: end),
                           h3.versionBits == h1.versionBits,
                           h3.layerBits == h1.layerBits,
                           h3.sampleRate == h1.sampleRate {
                            startPos = pos
                            break
                        }
                    }
                }
                pos += 1
            }

            guard let lockedStart = startPos,
                  let first = parseMPEGHeader(ptr: ptr, pos: lockedStart, end: end) else {
                return nil
            }

            var totalSamples = 0
            var validFrames = 0
            pos = lockedStart

            while pos + 4 <= end {
                if end - pos <= 256 && matchesASCII(ptr, at: pos, end: end, bytes: tagBytes) {
                    break
                }
                if matchesASCII(ptr, at: pos, end: end, bytes: apeBytes) ||
                   matchesASCII(ptr, at: pos, end: end, bytes: lyricsBytes) {
                    break
                }

                if let h = parseMPEGHeader(ptr: ptr, pos: pos, end: end),
                   h.versionBits == first.versionBits,
                   h.layerBits == first.layerBits,
                   h.sampleRate == first.sampleRate {
                    let nextPos = pos + h.frameLength
                    guard nextPos > pos && nextPos <= end else { break }

                    // Skip Xing/Info/VBRI header frame so it never inflates or poisons the count.
                    if validFrames == 0 && isVBRInfoFrame(ptr: ptr, pos: pos, end: end, header: h) {
                        pos = nextPos
                        continue
                    }

                    totalSamples += h.samplesPerFrame
                    validFrames += 1
                    pos = nextPos
                } else {
                    // Resync cleanly over short corrupted gaps or mid-stream padding.
                    var resynced = false
                    let resyncLimit = min(end, pos + 4096)
                    var search = pos + 1
                    while search + 4 <= resyncLimit {
                        if let hs = parseMPEGHeader(ptr: ptr, pos: search, end: end),
                           hs.versionBits == first.versionBits,
                           hs.layerBits == first.layerBits,
                           hs.sampleRate == first.sampleRate {
                            let nextSearch = search + hs.frameLength
                            if let hs2 = parseMPEGHeader(ptr: ptr, pos: nextSearch, end: end),
                               hs2.versionBits == first.versionBits,
                               hs2.layerBits == first.layerBits,
                               hs2.sampleRate == first.sampleRate {
                                pos = search
                                resynced = true
                                break
                            }
                        }
                        search += 1
                    }
                    if !resynced { break }
                }
            }

            guard validFrames >= 10, first.sampleRate > 0 else { return nil }
            let secs = Double(totalSamples) / Double(first.sampleRate)
            return isValid(secs) ? secs : nil
        }
    }

    private static func matchesASCII(_ ptr: UnsafePointer<UInt8>, at pos: Int, end: Int, bytes: [UInt8]) -> Bool {
        guard pos >= 0 && pos + bytes.count <= end else { return false }
        for i in 0..<bytes.count {
            if ptr[pos + i] != bytes[i] { return false }
        }
        return true
    }

    private static func skipLeadingID3v2(ptr: UnsafePointer<UInt8>, start: Int, end: Int) -> Int {
        var pos = start
        while pos + 10 <= end && matchesASCII(ptr, at: pos, end: end, bytes: id3Bytes) {
            let flags = ptr[pos + 5]
            let s0 = ptr[pos + 6]
            let s1 = ptr[pos + 7]
            let s2 = ptr[pos + 8]
            let s3 = ptr[pos + 9]
            if ((s0 | s1 | s2 | s3) & 0x80) != 0 { break }
            let tagSize = (Int(s0) << 21) | (Int(s1) << 14) | (Int(s2) << 7) | Int(s3)
            let footer = (flags & 0x10) != 0 ? 10 : 0
            let nextPos = pos + 10 + tagSize + footer
            guard nextPos > pos && nextPos <= end else { return end }
            pos = nextPos
        }
        return pos
    }

    private static func trimTrailingTags(ptr: UnsafePointer<UInt8>, count: Int) -> Int {
        var end = count
        if end >= 128 && matchesASCII(ptr, at: end - 128, end: end, bytes: tagBytes) {
            end -= 128
        }
        if end >= 32 && matchesASCII(ptr, at: end - 32, end: end, bytes: apeBytes) {
            let footer = end - 32
            let sizeU32 = UInt32(ptr[footer + 12])
                | (UInt32(ptr[footer + 13]) << 8)
                | (UInt32(ptr[footer + 14]) << 16)
                | (UInt32(ptr[footer + 15]) << 24)
            let flags = UInt32(ptr[footer + 20])
                | (UInt32(ptr[footer + 21]) << 8)
                | (UInt32(ptr[footer + 22]) << 16)
                | (UInt32(ptr[footer + 23]) << 24)
            if sizeU32 >= 32 && sizeU32 <= UInt32(end) {
                let headerSize = (flags & 0x8000_0000) != 0 ? 32 : 0
                let totalBytes = Int(sizeU32) + headerSize
                if totalBytes <= end {
                    end -= totalBytes
                }
            }
        }
        return end
    }

    private static func parseMPEGHeader(ptr: UnsafePointer<UInt8>, pos: Int, end: Int) -> MPEGFrameHeader? {
        guard pos >= 0 && pos + 4 <= end else { return nil }
        let b0 = ptr[pos]
        let b1 = ptr[pos + 1]
        let b2 = ptr[pos + 2]
        let b3 = ptr[pos + 3]

        guard b0 == 0xFF && (b1 & 0xE0) == 0xE0 else { return nil }

        let versionBits = Int((b1 >> 3) & 0x03) // 0=2.5, 1=reserved, 2=2, 3=1
        let layerBits = Int((b1 >> 1) & 0x03)   // 0=reserved, 1=III, 2=II, 3=I
        let bitrateIdx = Int((b2 >> 4) & 0x0F)
        let srIdx = Int((b2 >> 2) & 0x03)
        let padding = Int((b2 >> 1) & 0x01)
        let channelMode = Int((b3 >> 6) & 0x03)

        guard versionBits != 1,
              layerBits != 0,
              bitrateIdx != 0,
              bitrateIdx != 15,
              srIdx != 3 else {
            return nil
        }

        let sampleRate: Int
        let bitrate: Int
        let samplesPerFrame: Int
        let frameLength: Int

        if versionBits == 3 {
            sampleRate = srV1[srIdx]
            if layerBits == 3 {
                bitrate = bitrateV1L1[bitrateIdx] * 1000
                samplesPerFrame = 384
                frameLength = (12 * bitrate / sampleRate + padding) * 4
            } else if layerBits == 2 {
                bitrate = bitrateV1L2[bitrateIdx] * 1000
                samplesPerFrame = 1152
                frameLength = 144 * bitrate / sampleRate + padding
            } else {
                bitrate = bitrateV1L3[bitrateIdx] * 1000
                samplesPerFrame = 1152
                frameLength = 144 * bitrate / sampleRate + padding
            }
        } else {
            sampleRate = (versionBits == 2) ? srV2[srIdx] : srV25[srIdx]
            if layerBits == 3 {
                bitrate = bitrateV2L1[bitrateIdx] * 1000
                samplesPerFrame = 384
                frameLength = (12 * bitrate / sampleRate + padding) * 4
            } else if layerBits == 2 {
                bitrate = bitrateV2L23[bitrateIdx] * 1000
                samplesPerFrame = 1152
                frameLength = 144 * bitrate / sampleRate + padding
            } else {
                bitrate = bitrateV2L23[bitrateIdx] * 1000
                samplesPerFrame = 576
                frameLength = 72 * bitrate / sampleRate + padding
            }
        }

        guard sampleRate > 0 && frameLength >= 4 else { return nil }
        return MPEGFrameHeader(
            versionBits: versionBits,
            layerBits: layerBits,
            sampleRate: sampleRate,
            samplesPerFrame: samplesPerFrame,
            frameLength: frameLength,
            channelMode: channelMode
        )
    }

    private static func isVBRInfoFrame(
        ptr: UnsafePointer<UInt8>,
        pos: Int,
        end: Int,
        header: MPEGFrameHeader
    ) -> Bool {
        if header.layerBits == 1 {
            let sideInfoSize: Int
            if header.versionBits == 3 {
                sideInfoSize = (header.channelMode == 3) ? 17 : 32
            } else {
                sideInfoSize = (header.channelMode == 3) ? 9 : 17
            }
            let xingPos = pos + 4 + sideInfoSize
            if matchesASCII(ptr, at: xingPos, end: end, bytes: xingBytes) ||
               matchesASCII(ptr, at: xingPos, end: end, bytes: infoBytes) {
                return true
            }
        }

        if matchesASCII(ptr, at: pos + 36, end: end, bytes: vbriBytes) {
            return true
        }

        return false
    }
}

final class AudioPlayerManager: NSObject, ObservableObject, AVAudioPlayerDelegate, VLCMediaPlayerDelegate {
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
    @Published var playbackDiagnostic: String = ""
    @Published var filenameOrder: FilenameOrder = .titleDashArtist

    // 3-tier offline playback:
    // 1) AVAudioPlayer for local audio files (instant, zero buffering stall)
    // 2) Clean AVPlayer (no PreferPreciseDurationAndTimingKey) for video containers or AVAudioPlayer fallback
    // 3) Fresh VLCMediaPlayer per track for Opus/OGG/WMA/MKV or any fallback
    private let audioPlayerExtensions: Set<String> = [
        "mp3", "m4a", "m4b", "m4r", "aac", "wav", "wave",
        "aiff", "aif", "aifc", "caf", "alac", "flac"
    ]
    private let avPlayerOnlyExtensions: Set<String> = [
        "mp4", "m4v", "mov"
    ]
    private lazy var nativeExtensions: Set<String> = audioPlayerExtensions.union(avPlayerOnlyExtensions)

    private var activeEngine: ActiveEngine = .none
    private var avAudioPlayer: AVAudioPlayer?
    private var avPlayer: AVPlayer?
    private var avItemStatusObs: NSKeyValueObservation?
    private var avEndObserver: NSObjectProtocol?
    private var avFailObserver: NSObjectProtocol?
    private var vlcPlayer: VLCMediaPlayer?

    private var playbackGeneration: Int = 0
    private var didRetryAVAudioPlayer = false
    private var didTryAVPlayerFallbackForCurrentTrack = false
    private var didTryVLCFallbackForCurrentTrack = false
    private var lastPlaybackFailureReason: String?

    private var progressTimer: Timer?
    private var playStartDate: Date = .distantPast
    private var lastSeekDate: Date = .distantPast
    private var didAdvanceForCurrentTrack = false
    private var shouldResumeAfterInterruption = false
    private var lastPlayedID: String?

    private var vlcPendingDurationTrackID: String?
    private var vlcPendingDurationCandidate: Double?

    private let stateKey = "deckplay_deck_state_v1"
    // Bumped to v2 to clear old false misses from MusicBrainz 503s.
    private let coverAttemptsKey = "deckplay_cover_attempts_v2"
    private let legacyDurationKeys = [
        "deckplay_durations_v1",
        "deckplay_durations_v2",
        "deckplay_duration_sources_v2"
    ]
    // Bumped to v3 to discard overestimated VBR/header duration estimates cached by v1/v2.
    private let durationsKey = "deckplay_durations_v3"
    private let durationSourcesKey = "deckplay_duration_sources_v3"
    private let metadataOverridesKey = "deckplay_metadata_overrides_v1"
    private let filenameOrderKey = "deckplay_filename_order_v1"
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

    private var durationSourceMap: [String: Int] = [:]
    private var metadataOverrides: [String: TrackMetadataOverride] = [:]
    private var coverAttempts: [String: Double] = [:]
    private var coverFetchQueue: [String] = []
    private var queuedCoverIDs: Set<String> = []
    private var coverFetchTask: Task<Void, Never>?
    private var coverLoopGeneration: Int = 0
    private var metadataTask: Task<Void, Never>?
    private var metadataScanGeneration: Int = 0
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
        avAudioPlayer?.delegate = nil
        avAudioPlayer?.stop()
        avPlayer?.pause()
        vlcPlayer?.delegate = nil
        vlcPlayer?.stop()
    }

    private func isValidDuration(_ secs: Double) -> Bool {
        secs.isFinite && secs >= 1.0 && secs < 43_200.0
    }

    // MARK: - Audio Session, Route Disconnect & Lock Screen / AirPods Controls

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
        } catch {
            let nsErr = error as NSError
            playbackDiagnostic = "Session error (\(nsErr.code))"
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

        center.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func handleAppDidBecomeActive() {
        guard activeEngine != .none else { return }
        configureAudioSession()
        guard isPlaying else { return }

        switch activeEngine {
        case .avAudioPlayer:
            if let p = avAudioPlayer, !p.isPlaying {
                p.play()
            }
        case .avFoundation:
            if let p = avPlayer, p.rate == 0 {
                p.play()
            }
        case .vlc:
            if let p = vlcPlayer, !p.isPlaying, p.state == .paused {
                p.play()
            }
        case .none:
            break
        }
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

        if isValidDuration(duration) {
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
        // Discard stale v1/v2 durations once so every song gets accurately re-measured.
        for key in legacyDurationKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }

        if let dict = UserDefaults.standard.dictionary(forKey: coverAttemptsKey) as? [String: Double] {
            coverAttempts = dict
        }
        if let savedDurs = UserDefaults.standard.dictionary(forKey: durationsKey) as? [String: Double] {
            durationMap = savedDurs.filter { isValidDuration($0.value) }
        }
        if let savedSources = UserDefaults.standard.dictionary(forKey: durationSourcesKey) as? [String: Int] {
            durationSourceMap = savedSources.filter { durationMap[$0.key] != nil }
        }
        if let rawOrder = UserDefaults.standard.string(forKey: filenameOrderKey),
           let order = FilenameOrder(rawValue: rawOrder) {
            filenameOrder = order
        }
        if let data = UserDefaults.standard.data(forKey: metadataOverridesKey),
           let decoded = try? JSONDecoder().decode([String: TrackMetadataOverride].self, from: data) {
            metadataOverrides = decoded
        }
    }

    private func saveCoverAttempts() {
        UserDefaults.standard.set(coverAttempts, forKey: coverAttemptsKey)
    }

    private func saveDurations() {
        UserDefaults.standard.set(durationMap, forKey: durationsKey)
        UserDefaults.standard.set(durationSourceMap, forKey: durationSourcesKey)
    }

    private func saveMetadataOverrides() {
        if let data = try? JSONEncoder().encode(metadataOverrides) {
            UserDefaults.standard.set(data, forKey: metadataOverridesKey)
        }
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

    // MARK: - Title / Artist Correction Controls

    func hasMetadataOverride(for trackID: String) -> Bool {
        metadataOverrides[trackID] != nil
    }

    func setFilenameOrder(_ newOrder: FilenameOrder) {
        guard filenameOrder != newOrder else { return }
        filenameOrder = newOrder
        UserDefaults.standard.set(newOrder.rawValue, forKey: filenameOrderKey)

        // Re-parse tracks without manual overrides; embedded ID3 tags will still win in scan.
        tracks = tracks.map { track in
            if let override = metadataOverrides[track.id] {
                var copy = track
                copy.title = override.title
                copy.artist = override.artist
                return copy
            }
            return Track.fallback(forFileName: track.id, order: newOrder)
        }

        // Retry covers only for songs that don't have one yet.
        for track in tracks where artworkMap[track.id] == nil {
            coverAttempts.removeValue(forKey: track.id)
        }
        saveCoverAttempts()

        updateNowPlayingInfo()
        startSequentialMetadataScan(for: tracks)
        statusMessage = "Filename format set to \"\(newOrder.displayName)\"."
    }

    func swapTitleAndArtist(for track: Track, refetchCover: Bool = false) {
        guard let idx = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        let newTitle = tracks[idx].artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let newArtist = tracks[idx].title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty && !newArtist.isEmpty else { return }

        applyMetadataOverride(
            trackID: track.id,
            title: newTitle,
            artist: newArtist,
            refetchCover: refetchCover
        )
    }

    func updateTrackMetadata(for track: Track, title: String, artist: String, refetchCover: Bool = false) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let finalArtist = cleanArtist.isEmpty ? "Local Audio" : cleanArtist

        applyMetadataOverride(
            trackID: track.id,
            title: cleanTitle,
            artist: finalArtist,
            refetchCover: refetchCover
        )
    }

    private func applyMetadataOverride(
        trackID: String,
        title: String,
        artist: String,
        refetchCover: Bool
    ) {
        guard let idx = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        tracks[idx].title = title
        tracks[idx].artist = artist
        metadataOverrides[trackID] = TrackMetadataOverride(title: title, artist: artist)
        saveMetadataOverrides()

        if currentTrack?.id == trackID {
            updateNowPlayingInfo()
        }

        if refetchCover {
            try? FileManager.default.removeItem(at: Track.coverFileURL(for: trackID))
            artworkMap.removeValue(forKey: trackID)
            coverAttempts.removeValue(forKey: trackID)
            saveCoverAttempts()
            enqueueCoverFetch(trackID: trackID, prioritize: currentTrack?.id == trackID)
            if currentTrack?.id == trackID {
                updateNowPlayingInfo()
            }
        } else if artworkMap[trackID] == nil {
            coverAttempts.removeValue(forKey: trackID)
            saveCoverAttempts()
            enqueueCoverFetch(trackID: trackID, prioritize: currentTrack?.id == trackID)
        }
    }

    func resetTrackMetadataOverride(for track: Track) {
        metadataOverrides.removeValue(forKey: track.id)
        saveMetadataOverrides()
        if let idx = tracks.firstIndex(where: { $0.id == track.id }) {
            tracks[idx] = Track.fallback(forFileName: track.id, order: filenameOrder)
        }
        updateNowPlayingInfo()
        startSequentialMetadataScan(for: tracks)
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
        durationSourceMap = durationSourceMap.filter { validSet.contains($0.key) }
        artworkMap = artworkMap.filter { validSet.contains($0.key) }
        coverAttempts = coverAttempts.filter { validSet.contains($0.key) }
        metadataOverrides = metadataOverrides.filter { validSet.contains($0.key) }
        saveCoverAttempts()
        saveDurations()
        saveMetadataOverrides()

        let existingMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let updatedTracks = fileNames.map { fileName -> Track in
            var track = existingMap[fileName] ?? Track.fallback(forFileName: fileName, order: filenameOrder)
            if let override = metadataOverrides[fileName] {
                track.title = override.title
                track.artist = override.artist
            }
            return track
        }
        tracks = updatedTracks

        reconcileQueueWithLibrary()

        // Load locally cached covers immediately without hitting network decoders in parallel.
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
        durationSourceMap.removeValue(forKey: track.id)
        coverAttempts.removeValue(forKey: track.id)
        metadataOverrides.removeValue(forKey: track.id)
        saveCoverAttempts()
        saveDurations()
        saveMetadataOverrides()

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
        metadataScanGeneration &+= 1
        let scanGen = metadataScanGeneration

        // Put the active track first safely (valid strict ordering, no comparator bug).
        let ordered: [Track]
        if let currentID = currentTrack?.id,
           let current = allTracks.first(where: { $0.id == currentID }) {
            ordered = [current] + allTracks.filter { $0.id != currentID }
        } else {
            ordered = allTracks
        }

        let nativeExts = nativeExtensions
        let audioExts = audioPlayerExtensions

        metadataTask = Task { [weak self] in
            var unsavedDurationUpdates = 0

            for track in ordered {
                if Task.isCancelled { break }

                let ext = track.fileExtension.lowercased()
                let isNative = nativeExts.contains(ext)
                let isAudioOnly = audioExts.contains(ext)

                var parsedDuration: Double?
                var parsedDurationSource: DurationSource?
                var embeddedTitle: String?
                var embeddedArtist: String?
                var embeddedArtData: Data?

                if isNative {
                    if let measured = await ExactDurationScanner.measureDuration(
                        for: track.url,
                        fileExtension: ext,
                        isAudioOnly: isAudioOnly
                    ) {
                        parsedDuration = measured.seconds
                        parsedDurationSource = measured.source
                    }

                    if Task.isCancelled { break }

                    // Separate clean asset for tags/artwork so metadata loading never triggers header-based duration quirks.
                    let metaAsset = AVURLAsset(url: track.url)
                    if let items = try? await metaAsset.load(.commonMetadata) {
                        let titleItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierTitle).first
                        let artistItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtist).first
                        let artworkItem = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first

                        embeddedTitle = try? await titleItem?.load(.stringValue)
                        embeddedArtist = try? await artistItem?.load(.stringValue)
                        embeddedArtData = try? await artworkItem?.load(.dataValue)
                    }
                }

                if Task.isCancelled { break }

                let finalDuration = parsedDuration
                let finalDurationSource = parsedDurationSource
                let finalTitle = embeddedTitle
                let finalArtist = embeddedArtist
                let finalArtData = embeddedArtData
                let trackID = track.id

                let updatedDuration = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.metadataScanGeneration == scanGen else { return false }
                    var didUpdateDur = false
                    var changedCurrent = false

                    if let secs = finalDuration, let src = finalDurationSource {
                        didUpdateDur = self.applyDuration(secs, for: trackID, source: src, saveImmediately: false)
                        if didUpdateDur && self.currentTrack?.id == trackID {
                            changedCurrent = true
                        }
                    }

                    if let idx = self.tracks.firstIndex(where: { $0.id == trackID }),
                       self.metadataOverrides[trackID] == nil {
                        let cleanTitle = finalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let cleanArtist = finalArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let artistIsGeneric = cleanArtist.isEmpty ||
                            cleanArtist.lowercased() == "unknown artist" ||
                            cleanArtist.lowercased() == "local audio"

                        if !cleanTitle.isEmpty {
                            if artistIsGeneric && (cleanTitle.contains(" - ") || cleanTitle.contains(" – ") || cleanTitle.contains(" — ")) {
                                let split = Track.parseDisplayMetadata(
                                    from: cleanTitle,
                                    defaultArtist: self.tracks[idx].artist,
                                    order: self.filenameOrder
                                )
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
                        await MainActor.run { [weak self] in
                            guard let self, self.metadataScanGeneration == scanGen else { return }
                            self.saveDurations()
                        }
                        unsavedDurationUpdates = 0
                    }
                }

                await Task.yield()
            }

            if unsavedDurationUpdates > 0 {
                await MainActor.run { [weak self] in
                    guard let self, self.metadataScanGeneration == scanGen else { return }
                    self.saveDurations()
                }
            }
        }
    }

    @discardableResult
    private func applyDuration(
        _ secs: Double,
        for trackID: String,
        source: DurationSource,
        saveImmediately: Bool = true
    ) -> Bool {
        guard isValidDuration(secs) else { return false }

        let existing = durationMap[trackID]
        let existingSourceRaw = durationSourceMap[trackID] ?? 0
        let playedPastExisting = (currentTrack?.id == trackID && existing != nil && currentTime > (existing ?? 0) + 1.0 && secs > currentTime)

        var shouldUpdate = false
        if existing == nil {
            shouldUpdate = true
        } else if source.rawValue > existingSourceRaw {
            shouldUpdate = true
        } else if source.rawValue == existingSourceRaw, abs((existing ?? 0) - secs) > 0.5 {
            shouldUpdate = true
        } else if playedPastExisting {
            shouldUpdate = true
        }

        if shouldUpdate {
            durationMap[trackID] = secs
            durationSourceMap[trackID] = max(source.rawValue, playedPastExisting ? source.rawValue : existingSourceRaw)
            if saveImmediately {
                saveDurations()
            }
        }

        if currentTrack?.id == trackID, let resolved = durationMap[trackID], abs(duration - resolved) > 0.5 {
            duration = resolved
        }

        return shouldUpdate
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
                    while !self.coverFetchQueue.isEmpty {
                        let nextID = self.coverFetchQueue.removeFirst()
                        self.pendingCoverCount = self.coverFetchQueue.count
                        guard self.artworkMap[nextID] == nil, let track = self.trackMap[nextID] else {
                            self.queuedCoverIDs.remove(nextID)
                            continue
                        }
                        return (track.id, track.title, track.artist, Track.coverFileURL(for: track.id))
                    }
                    return nil
                }

                guard let payload = nextPayload else { break }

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

    // MARK: - Playback Controls (AVAudioPlayer → Clean AVPlayer → Fresh VLCKit)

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

        if let oldAudio = avAudioPlayer {
            oldAudio.delegate = nil
            oldAudio.stop()
            avAudioPlayer = nil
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
            playbackDiagnostic = "File missing"
            statusMessage = "File not found on disk: \"\(track.id)\". Try Library → ••• → Rescan Library."
            updateNowPlayingInfo()
            return
        }

        if let fileSize = Track.fileSizeBytes(at: track.url), fileSize == 0 {
            teardownPlayers()
            isPlaying = false
            playbackDiagnostic = "Empty file (0 B)"
            statusMessage = "This file is empty (0 bytes) and cannot be played: \"\(track.id)\"."
            updateNowPlayingInfo()
            return
        }

        shouldResumeAfterInterruption = false
        didAdvanceForCurrentTrack = false
        didRetryAVAudioPlayer = false
        didTryAVPlayerFallbackForCurrentTrack = false
        didTryVLCFallbackForCurrentTrack = false
        lastPlaybackFailureReason = nil
        vlcPendingDurationTrackID = nil
        vlcPendingDurationCandidate = nil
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
        if audioPlayerExtensions.contains(ext) {
            startWithAVAudioPlayer(track: track, generation: gen)
        } else if avPlayerOnlyExtensions.contains(ext) {
            didTryAVPlayerFallbackForCurrentTrack = true
            startWithAVPlayer(track: track, generation: gen)
        } else {
            didTryAVPlayerFallbackForCurrentTrack = true
            startWithVLC(track: track, generation: gen)
        }

        saveState()
        updateNowPlayingInfo()

        if artworkMap[track.id] == nil {
            enqueueCoverFetch(trackID: track.id, prioritize: true)
        }
    }

    private func startWithAVAudioPlayer(track: Track, generation gen: Int) {
        guard playbackGeneration == gen else { return }

        do {
            let player = try AVAudioPlayer(contentsOf: track.url)
            player.delegate = self
            player.volume = 1.0
            player.enableRate = false

            guard player.prepareToPlay() else {
                fallbackAfterAudioEngineFailure(
                    track: track,
                    generation: gen,
                    reason: "AVAudioPlayer prepareToPlay failed"
                )
                return
            }

            if !player.play() {
                configureAudioSession()
                guard player.play() else {
                    fallbackAfterAudioEngineFailure(
                        track: track,
                        generation: gen,
                        reason: "AVAudioPlayer play() returned false"
                    )
                    return
                }
            }

            avAudioPlayer = player
            activeEngine = .avAudioPlayer
            isPlaying = true
            playStartDate = Date()
            playbackDiagnostic = "AVAudioPlayer • \(track.fileExtension)"

            if isValidDuration(player.duration) {
                applyDuration(player.duration, for: track.id, source: .avAudioPlayer)
            }
        } catch {
            fallbackAfterAudioEngineFailure(
                track: track,
                generation: gen,
                reason: error.localizedDescription
            )
        }
    }

    private func fallbackAfterAudioEngineFailure(track: Track, generation gen: Int, reason: String) {
        guard playbackGeneration == gen else { return }
        lastPlaybackFailureReason = reason
        teardownPlayers()

        if !didTryAVPlayerFallbackForCurrentTrack {
            didTryAVPlayerFallbackForCurrentTrack = true
            startWithAVPlayer(track: track, generation: gen)
        } else if !didTryVLCFallbackForCurrentTrack {
            didTryVLCFallbackForCurrentTrack = true
            startWithVLC(track: track, generation: gen)
        } else {
            isPlaying = false
            playbackDiagnostic = "Failed: \(reason)"
            statusMessage = "Unable to play \"\(track.id)\": \(reason)"
            updateNowPlayingInfo()
        }
    }

    private func startWithAVPlayer(track: Track, generation gen: Int) {
        guard playbackGeneration == gen else { return }

        // Clean AVPlayerItem(url:) without PreferPreciseDurationAndTimingKey avoids silent MP3 stalls.
        let item = AVPlayerItem(url: track.url)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.isMuted = false
        player.volume = 1.0

        avItemStatusObs = item.observe(\.status, options: [.new, .initial]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let isNumeric = observedItem.duration.isNumeric
            let secs = isNumeric ? observedItem.duration.seconds : 0
            let errText = observedItem.error?.localizedDescription

            DispatchQueue.main.async {
                guard let self, self.playbackGeneration == gen else { return }
                switch status {
                case .readyToPlay:
                    self.playbackDiagnostic = "AVPlayer • \(track.fileExtension)"
                    if isNumeric && self.isValidDuration(secs) {
                        self.applyDuration(secs, for: track.id, source: .avPlayer)
                    }
                    self.updateNowPlayingInfo()
                case .failed:
                    let combined = errText ?? self.lastPlaybackFailureReason ?? "unsupported format"
                    if !self.didTryVLCFallbackForCurrentTrack {
                        self.didTryVLCFallbackForCurrentTrack = true
                        self.teardownPlayers()
                        self.startWithVLC(track: track, generation: gen)
                    } else {
                        self.isPlaying = false
                        self.playbackDiagnostic = "Failed: \(combined)"
                        self.statusMessage = "Unable to play \"\(track.id)\": \(combined)"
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
            let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            if !self.didTryVLCFallbackForCurrentTrack {
                self.didTryVLCFallbackForCurrentTrack = true
                self.teardownPlayers()
                self.startWithVLC(track: track, generation: gen)
            } else {
                self.isPlaying = false
                let msg = err ?? "decode error"
                self.playbackDiagnostic = "Failed: \(msg)"
                self.statusMessage = "Playback stopped for \"\(track.id)\": \(msg)"
                self.updateNowPlayingInfo()
            }
        }

        avPlayer = player
        activeEngine = .avFoundation
        playStartDate = Date()
        playbackDiagnostic = "AVPlayer • \(track.fileExtension) (loading…)"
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
        vlcPendingDurationTrackID = nil
        vlcPendingDurationCandidate = nil
        playStartDate = Date()
        playbackDiagnostic = "VLC • \(track.fileExtension) (opening…)"
        player.play()
        isPlaying = true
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
        case .avAudioPlayer:
            avAudioPlayer?.pause()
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
        case .avAudioPlayer:
            guard let p = avAudioPlayer else {
                if !tracks.isEmpty { playCurrentIndex() }
                return
            }
            if !p.play() {
                configureAudioSession()
                if !p.play() {
                    if let track = currentTrack {
                        fallbackAfterAudioEngineFailure(
                            track: track,
                            generation: playbackGeneration,
                            reason: "AVAudioPlayer resume failed"
                        )
                    }
                    return
                }
            }
        case .avFoundation:
            avPlayer?.volume = 1.0
            avPlayer?.isMuted = false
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
        playbackDiagnostic = ""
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
        case .avAudioPlayer:
            if let player = avAudioPlayer {
                let target = isValidDuration(player.duration)
                    ? min(clamped, max(player.duration - 0.1, 0))
                    : clamped
                player.currentTime = target
            }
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

    // MARK: - AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.activeEngine == .avAudioPlayer,
                  player === self.avAudioPlayer else { return }
            if flag {
                self.handleTrackFinished()
            } else if let track = self.currentTrack {
                self.fallbackAfterAudioEngineFailure(
                    track: track,
                    generation: self.playbackGeneration,
                    reason: "AVAudioPlayer decode interrupted"
                )
            }
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let errText = error?.localizedDescription ?? "decode error"
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.activeEngine == .avAudioPlayer,
                  player === self.avAudioPlayer else { return }
            if let track = self.currentTrack {
                self.fallbackAfterAudioEngineFailure(
                    track: track,
                    generation: self.playbackGeneration,
                    reason: errText
                )
            }
        }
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
        case .avAudioPlayer:
            guard let player = avAudioPlayer else { return }
            let curSec = player.currentTime
            let lenSec = player.duration

            if isValidDuration(lenSec), let tid = currentTrack?.id {
                let prev = duration
                applyDuration(lenSec, for: tid, source: .avAudioPlayer)
                if abs(duration - prev) > 0.5 || abs(duration - lastReportedDuration) > 0.5 {
                    shouldUpdateNowPlaying = true
                }
            }

            if !recentlySought && curSec.isFinite && curSec >= 0 {
                currentTime = duration > 0 ? min(curSec, duration) : curSec
            }

            let actuallyPlaying = player.isPlaying
            if isPlaying && !actuallyPlaying && elapsedSinceStart > 2.0 && curSec < 0.05 {
                if !didRetryAVAudioPlayer {
                    didRetryAVAudioPlayer = true
                    configureAudioSession()
                    if player.play() {
                        return
                    }
                }
                if let track = currentTrack {
                    fallbackAfterAudioEngineFailure(
                        track: track,
                        generation: playbackGeneration,
                        reason: "AVAudioPlayer stalled at 0:00"
                    )
                    return
                }
            }

            if elapsedSinceStart > 1.5 && actuallyPlaying != isPlaying {
                isPlaying = actuallyPlaying
                shouldUpdateNowPlaying = true
            }

            if shouldUpdateNowPlaying || currentTrack?.id != lastReportedTrackID || isPlaying != lastReportedPlaying {
                updateNowPlayingInfo()
            }

        case .avFoundation:
            guard let player = avPlayer, let item = player.currentItem else { return }
            let curSec = player.currentTime().seconds
            let itemReady = (item.status == .readyToPlay)
            let isNumeric = item.duration.isNumeric
            let lenSec = isNumeric ? item.duration.seconds : 0

            if itemReady && isNumeric && isValidDuration(lenSec), let tid = currentTrack?.id {
                let prev = duration
                applyDuration(lenSec, for: tid, source: .avPlayer)
                if abs(duration - prev) > 0.5 || abs(duration - lastReportedDuration) > 0.5 {
                    shouldUpdateNowPlaying = true
                }
            }

            if !recentlySought && curSec.isFinite && curSec >= 0 {
                currentTime = duration > 0 ? min(curSec, duration) : curSec
            }

            let ratePlaying = player.rate > 0

            // Watchdog for silent AVPlayer stalls where status never switches to .failed.
            if isPlaying && elapsedSinceStart > 3.5 && (!curSec.isFinite || curSec < 0.05) && !ratePlaying {
                if !didTryVLCFallbackForCurrentTrack, let track = currentTrack {
                    let gen = playbackGeneration
                    didTryVLCFallbackForCurrentTrack = true
                    teardownPlayers()
                    startWithVLC(track: track, generation: gen)
                    return
                } else if elapsedSinceStart > 6.0 {
                    isPlaying = false
                    playbackDiagnostic = "AVPlayer stalled at 0:00"
                    if let track = currentTrack {
                        statusMessage = "Unable to play \"\(track.id)\" (stalled at 0:00)."
                    }
                    updateNowPlayingInfo()
                    return
                }
            }

            if elapsedSinceStart > 1.5 && itemReady && ratePlaying != isPlaying {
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
            let state = player.state
            let hasSavedDuration = currentTrack.flatMap { durationMap[$0.id] } != nil
            let posSec = (hasSavedDuration && posValue.isFinite && posValue > 0 && posValue <= 1.0 && duration > 0)
                ? posValue * duration
                : 0
            let curSec = vlcTimeSec > 0 ? vlcTimeSec : posSec

            let rawLenMs = player.media?.length.intValue ?? 0
            let lenSec = rawLenMs > 0 ? Double(rawLenMs) / 1000.0 : 0

            // Confirm VLC length across two consecutive polls while actively playing/paused
            // so transient opening/buffering estimates never poison durationMap.
            if (state == .playing || state == .paused),
               isValidDuration(lenSec),
               let tid = currentTrack?.id {
                if vlcPendingDurationTrackID == tid,
                   let prevCand = vlcPendingDurationCandidate,
                   abs(prevCand - lenSec) <= 1.0 {
                    let prev = duration
                    applyDuration(lenSec, for: tid, source: .vlc)
                    if abs(duration - prev) > 0.5 || abs(duration - lastReportedDuration) > 0.5 {
                        shouldUpdateNowPlaying = true
                    }
                } else {
                    vlcPendingDurationTrackID = tid
                    vlcPendingDurationCandidate = lenSec
                }
            }

            if !recentlySought {
                if curSec > 0 {
                    currentTime = duration > 0 ? min(curSec, duration) : curSec
                } else if isPlaying && state == .playing && hasSavedDuration && duration > 0 {
                    let estimated = lastReportedTime + Date().timeIntervalSince(lastReportedDate)
                    currentTime = min(max(currentTime, estimated), duration)
                }
            }

            if state == .stopped && elapsedSinceStart > 2.5 && isPlaying && curSec < 0.5 {
                isPlaying = false
                let name = currentTrack?.id ?? "this file"
                playbackDiagnostic = "VLC stopped at 0:00"
                statusMessage = "Unable to play \"\(name)\" (VLC stopped without decoding audio)."
                updateNowPlayingInfo()
                return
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
                self.playbackDiagnostic = "VLC • \(self.currentTrack?.fileExtension ?? "")"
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
                guard elapsedSinceStart > 1.5 else { return }
                if self.duration > 0 && self.currentTime >= self.duration - 2.0 {
                    self.handleTrackFinished()
                } else if self.currentTime < 0.5 && self.isPlaying {
                    self.isPlaying = false
                    let name = self.currentTrack?.id ?? "this file"
                    self.playbackDiagnostic = "VLC stopped at 0:00"
                    self.statusMessage = "Unable to play \"\(name)\" (VLC stopped without decoding audio)."
                    self.updateNowPlayingInfo()
                } else {
                    self.isPlaying = false
                    self.updateNowPlayingInfo()
                }
            case .error:
                self.isPlaying = false
                let name = self.currentTrack?.id ?? "this file"
                self.playbackDiagnostic = "VLC decode error"
                self.statusMessage = "Unable to decode \"\(name)\" (VLC error)."
                self.updateNowPlayingInfo()
            default:
                break
            }
        }
    }
}
