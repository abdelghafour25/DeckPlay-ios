import Foundation
import UIKit

enum CoverFetchOutcome {
    case found(UIImage)
    case notFound
    case networkError
}

private struct MBSearchResponse: Decodable {
    let recordings: [MBRecording]?
}

private struct MBRecording: Decodable {
    let score: Int?
    let releases: [MBRelease]?
}

private struct MBRelease: Decodable {
    let id: String
    let status: String?
    let releaseGroup: MBReleaseGroup?

    enum CodingKeys: String, CodingKey {
        case id
        case status
        case releaseGroup = "release-group"
    }
}

private struct MBReleaseGroup: Decodable {
    let id: String?
    let primaryType: String?
    let secondaryTypes: [String]?

    enum CodingKeys: String, CodingKey {
        case id
        case primaryType = "primary-type"
        case secondaryTypes = "secondary-types"
    }
}

actor CoverArtFetcher {
    static let shared = CoverArtFetcher()

    private let userAgent = "DeckPlay/1.0 (https://github.com/abdelghafour25/DeckPlay-ios)"
    private var lastMBRequestDate: Date = .distantPast
    private let minIntervalSeconds: TimeInterval = 1.15

    func fetchAndCacheCover(for track: Track) async -> CoverFetchOutcome {
        let rawTitle = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArtist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRealArtist = !rawArtist.isEmpty &&
            rawArtist.lowercased() != "local audio" &&
            rawArtist.lowercased() != "unknown artist" &&
            rawArtist.lowercased() != "unknown"

        let cleanTitle = stripFeaturedCredits(from: rawTitle)
        let cleanArtist = stripFeaturedCredits(from: rawArtist)

        var queries: [String] = []
        if hasRealArtist {
            let t = sanitizeLuceneTerm(cleanTitle)
            let a = sanitizeLuceneTerm(cleanArtist)
            if !t.isEmpty && !a.isEmpty {
                // Primary match for "Title - Artist" files
                queries.append("recording:\"\(t)\" AND artist:\"\(a)\"")
                // Fallback if a file happens to be named "Artist - Title"
                queries.append("recording:\"\(a)\" AND artist:\"\(t)\"")
            }
        }

        let titleOnly = sanitizeLuceneTerm(cleanTitle)
        if !titleOnly.isEmpty {
            queries.append("recording:\"\(titleOnly)\"")
        }

        var hadNetworkError = false

        for query in queries {
            let result = await searchMusicBrainz(query: query)
            switch result {
            case .networkError:
                hadNetworkError = true
                return .networkError
            case .notFound:
                continue
            case .candidates(let urlStrings):
                for urlStr in urlStrings {
                    guard let url = URL(string: urlStr) else { continue }
                    let imgResult = await downloadAndResizeImage(from: url)
                    switch imgResult {
                    case .success(let image, let jpegData):
                        let dest = Track.coverFileURL(for: track.id)
                        try? jpegData.write(to: dest, options: .atomic)
                        return .found(image)
                    case .missing:
                        continue
                    case .networkError:
                        hadNetworkError = true
                    }
                }
            }
        }

        return hadNetworkError ? .networkError : .notFound
    }

    private enum MBResult {
        case candidates([String])
        case notFound
        case networkError
    }

    private func searchMusicBrainz(query: String) async -> MBResult {
        await enforceRateLimit()

        var comps = URLComponents(string: "https://musicbrainz.org/ws/2/recording/")
        comps?.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "8")
        ]
        guard let url = comps?.url else { return .notFound }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 12

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkError }
            if http.statusCode == 429 || http.statusCode == 503 || http.statusCode >= 500 {
                return .networkError
            }
            guard (200...299).contains(http.statusCode) else {
                return .notFound
            }

            let decoded = try JSONDecoder().decode(MBSearchResponse.self, from: data)
            let urls = buildCandidateArtworkURLs(from: decoded.recordings ?? [])
            return urls.isEmpty ? .notFound : .candidates(urls)
        } catch let urlErr as URLError {
            switch urlErr.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed:
                return .networkError
            default:
                return .notFound
            }
        } catch {
            return .notFound
        }
    }

    private func buildCandidateArtworkURLs(from recordings: [MBRecording]) -> [String] {
        var releaseScores: [String: Int] = [:]
        var groupScores: [String: Int] = [:]

        for rec in recordings {
            let baseScore = rec.score ?? 0
            guard baseScore >= 55 else { continue }

            for rel in rec.releases ?? [] {
                var score = baseScore
                if rel.status?.lowercased() == "official" { score += 20 }

                let primary = rel.releaseGroup?.primaryType?.lowercased() ?? ""
                let secondaries = (rel.releaseGroup?.secondaryTypes ?? []).map { $0.lowercased() }

                switch primary {
                case "album": score += 16
                case "single": score += 13
                case "ep": score += 11
                default: break
                }

                if secondaries.contains("live") || secondaries.contains("karaoke") {
                    score -= 22
                } else if secondaries.contains("compilation") || secondaries.contains("remix") {
                    score -= 8
                } else {
                    score += 10
                }

                if let existing = releaseScores[rel.id] {
                    releaseScores[rel.id] = max(existing, score)
                } else {
                    releaseScores[rel.id] = score
                }

                if let gid = rel.releaseGroup?.id {
                    if let existing = groupScores[gid] {
                        groupScores[gid] = max(existing, score)
                    } else {
                        groupScores[gid] = score
                    }
                }
            }
        }

        let topReleases = releaseScores
            .sorted { $0.value > $1.value }
            .prefix(4)
            .map { "https://coverartarchive.org/release/\($0.key)/front-500" }

        let topGroups = groupScores
            .sorted { $0.value > $1.value }
            .prefix(3)
            .map { "https://coverartarchive.org/release-group/\($0.key)/front-500" }

        return Array(topReleases) + Array(topGroups)
    }

    private enum ImageResult {
        case success(UIImage, Data)
        case missing
        case networkError
    }

    private func downloadAndResizeImage(from url: URL) async -> ImageResult {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkError }
            if http.statusCode == 404 { return .missing }
            if http.statusCode == 429 || http.statusCode >= 500 { return .networkError }
            guard (200...299).contains(http.statusCode),
                  let rawImage = UIImage(data: data) else {
                return .missing
            }

            let resized = resizeImageIfNeeded(rawImage, maxDimension: 600)
            guard let jpeg = resized.jpegData(compressionQuality: 0.85) else {
                return .missing
            }
            return .success(resized, jpeg)
        } catch let urlErr as URLError {
            switch urlErr.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost:
                return .networkError
            default:
                return .missing
            }
        } catch {
            return .missing
        }
    }

    private func resizeImageIfNeeded(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }

        let scale = maxDimension / longest
        let targetSize = CGSize(width: round(size.width * scale), height: round(size.height * scale))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    private func enforceRateLimit() async {
        let elapsed = Date().timeIntervalSince(lastMBRequestDate)
        if elapsed < minIntervalSeconds {
            let waitNs = UInt64((minIntervalSeconds - elapsed) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: waitNs)
        }
        lastMBRequestDate = Date()
    }

    private func stripFeaturedCredits(from text: String) -> String {
        let pattern = #"(?i)\s*[\(\[]?\s*(?:feat\.?|ft\.?|featuring)\s+[^\)\]]+[\)\]]?"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(text.startIndex..., in: text)
            let stripped = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return text
    }

    private func sanitizeLuceneTerm(_ raw: String) -> String {
        let noQuotes = raw
            .replacingOccurrences(of: "\"", with: " ")
            .replacingOccurrences(of: "\\", with: " ")
        let cleaned = noQuotes
            .components(separatedBy: CharacterSet(charactersIn: "+-!(){}[]^~*?:;/"))
            .joined(separator: " ")
        return cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}
