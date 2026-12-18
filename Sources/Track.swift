import Foundation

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
        // Video containers (VLC plays their audio tracks)
        "mp4", "m4v", "mkv", "webm", "mov", "avi", "flv", "wmv", "ts",
        "m2ts", "mts", "vob", "ogv", "mpg", "mpeg", "divx"
    ]

    static func isSupportedMediaFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return !ext.isEmpty && supportedExtensions.contains(ext)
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

    static func fallback(forFileName fileName: String) -> Track {
        let ext = (fileName as NSString).pathExtension.uppercased()
        let base = (fileName as NSString).deletingPathExtension
        return Track(
            id: fileName,
            title: base.isEmpty ? fileName : base,
            artist: "Local Audio",
            fileExtension: ext.isEmpty ? "FILE" : ext
        )
    }
}
