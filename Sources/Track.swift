import Foundation

struct Track: Identifiable, Codable, Equatable {
    /// Filename relative to Documents/Music so Sideloadly refreshes never break paths.
    let id: String
    var title: String
    var artist: String
    var fileExtension: String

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
