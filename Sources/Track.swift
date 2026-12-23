import Foundation
import CryptoKit

enum FilenameOrder: String, Codable, CaseIterable, Identifiable {
    case titleDashArtist
    case artistDashTitle

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .titleDashArtist:
            return "Title - Artist"
        case .artistDashTitle:
            return "Artist - Title"
        }
    }
}

struct TrackMetadataOverride: Codable, Equatable {
    var title: String
    var artist: String
}

struct Track: Identifiable, Codable, Equatable {
    /// Filename relative to Documents/Music so Sideloadly refreshes never break paths.
    let id: String
    var title: String
    var artist: String
    var fileExtension: String

    /// Allowed audio and media-container extensions so stray .txt/.jpg/.lrc files are ignored.
    static let supportedExtensions: Set<String> = [
        // Audio formats
        "mp3", "m4a", "m4b", "m4p", "m4r", "aac", "flac", "wav", "wave",
        "aiff", "aif", "aifc", "alac", "caf", "au", "snd", "ogg", "oga",
        "opus", "spx", "wma", "asf", "ape", "wv", "mpc", "mpp", "mp+",
        "tta", "tak", "ofr", "ofs", "dsf", "dff", "ac3", "eac3", "dts",
        "dtshd", "amr", "awb", "ra", "rm", "ram", "mp2", "mp1", "mpa",
        "mka", "adts", "3gp", "3g2", "mid", "midi", "kar", "mod", "xm",
        "it", "s3m", "vox", "gsm", "pcm", "mlp", "thd",
        // Video containers (VLC/AVPlayer plays their audio tracks)
        "mp4", "m4v", "mkv", "webm", "mov", "avi", "flv", "wmv", "ts",
        "m2ts", "mts", "vob", "ogv", "mpg", "mpeg", "divx"
    ]

    static let imageExtensions: [String] = ["jpg", "jpeg", "png"]

    static func isSupportedMediaFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return !ext.isEmpty && supportedExtensions.contains(ext)
    }

    static func fileSizeBytes(at url: URL) -> Int64? {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize {
            return Int64(size)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let num = attrs[.size] as? NSNumber {
            return num.int64Value
        }
        return nil
    }

    var url: URL {
        Track.musicDirectoryURL.appendingPathComponent(id)
    }

    static var musicDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let musicDir = docs.appendingPathComponent("Music", isDirectory: true)
        if !FileManager.default.fileExists(atPath: musicDir.path) {
            try? FileManager.default.createDirectory(at: musicDir, withIntermediateDirectories: true)
        }
        return musicDir
    }

    static var coversDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let coversDir = docs.appendingPathComponent("Covers", isDirectory: true)
        if !FileManager.default.fileExists(atPath: coversDir.path) {
            try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        }
        return coversDir
    }

    /// Stable, filesystem-safe cache filename for a track's offline cover art.
    static func coverFileURL(for trackID: String) -> URL {
        let hash = SHA256.hash(data: Data(trackID.utf8))
            .compactMap { String(format: "%02x", $0) }
            .joined()
        return coversDirectoryURL.appendingPathComponent("\(hash).jpg")
    }

    /// Checks for a sidecar cover image saved right next to the audio file in Documents/Music.
    static func sidecarCoverURL(for trackID: String) -> URL? {
        let base = (trackID as NSString).deletingPathExtension
        let fm = FileManager.default
        for ext in imageExtensions {
            let candidate = musicDirectoryURL.appendingPathComponent("\(base).\(ext)")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Cleans download tags and splits hyphenated filenames according to the selected FilenameOrder.
    static func parseDisplayMetadata(
        from raw: String,
        defaultArtist: String = "Local Audio",
        order: FilenameOrder = .titleDashArtist
    ) -> (title: String, artist: String) {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Replace underscores with spaces when the name contains no regular spaces.
        if !working.contains(" ") && working.contains("_") {
            working = working.replacingOccurrences(of: "_", with: " ")
        }

        // Remove common download clutter tags in brackets/parentheses.
        let clutterPattern = #"(?i)\s*[\(\[]\s*(?:official\s*(?:music\s*)?(?:video|audio|lyric\s*video|lyrics|visualizer|hd|hq)|lyrics?|audio|visualizer|video|hd|hq|4k|explicit|clean|prod\.?[^\)\]]*)\s*[\)\]]"#
        if let regex = try? NSRegularExpression(pattern: clutterPattern) {
            let range = NSRange(working.startIndex..., in: working)
            working = regex.stringByReplacingMatches(in: working, range: range, withTemplate: "")
        }

        // Strip leading track numbers like "01. " or "2) ".
        let prefixNumPattern = #"^\s*\d{1,3}[\.\)]\s+"#
        if let regex = try? NSRegularExpression(pattern: prefixNumPattern) {
            let range = NSRange(working.startIndex..., in: working)
            working = regex.stringByReplacingMatches(in: working, range: range, withTemplate: "")
        }

        working = working
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")

        let separators = [" - ", " – ", " — "]
        for sep in separators where working.contains(sep) {
            var parts = working.components(separatedBy: sep)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            // Drop a leading numeric track prefix like "01 - Title - Artist" or "002 - Artist - Title".
            if parts.count >= 3,
               parts[0].count <= 3,
               parts[0].allSatisfy({ $0.isNumber }) {
                parts.removeFirst()
            }

            if parts.count >= 2 {
                let parsedArtist: String
                let parsedTitle: String

                switch order {
                case .titleDashArtist:
                    parsedArtist = parts.removeLast()
                    parsedTitle = parts.joined(separator: " - ")
                case .artistDashTitle:
                    parsedArtist = parts.removeFirst()
                    parsedTitle = parts.joined(separator: " - ")
                }

                if !parsedTitle.isEmpty && !parsedArtist.isEmpty {
                    return (title: parsedTitle, artist: parsedArtist)
                }
            }
        }

        return (title: working.isEmpty ? raw : working, artist: defaultArtist)
    }

    static func fallback(
        forFileName fileName: String,
        order: FilenameOrder = .titleDashArtist
    ) -> Track {
        let ext = (fileName as NSString).pathExtension.uppercased()
        let base = (fileName as NSString).deletingPathExtension
        let parsed = parseDisplayMetadata(from: base.isEmpty ? fileName : base, order: order)
        return Track(
            id: fileName,
            title: parsed.title,
            artist: parsed.artist,
            fileExtension: ext.isEmpty ? "FILE" : ext
        )
    }
}
