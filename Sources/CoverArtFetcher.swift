import Foundation
import UIKit

enum CoverFetchOutcome: Sendable {
    case found(Data)
    case notFound
    case rateLimited
    case networkError
}

actor CoverArtFetcher {
    static let shared = CoverArtFetcher()

    // MARK: - Provider Toggles & Optional Free Keys

    /// Set true to disable iTunes/Deezer/etc. and use MusicBrainz + Cover Art Archive only.
    private let useMusicBrainzOnly = false

    /// Deezer confirmed unauthenticated public API access closes in January 2027.
    /// Kept on as a short-lived fallback with an automatic circuit breaker once it shuts down.
    private let enableDeezerLegacyAPI = true

    /// TheAudioDB official free test key is "123" (light/personal use).
    /// Replace with a supporter key from theaudiodb.com if you want higher limits/v2.
    private let theAudioDBAPIKey = "123"

    private let enableWikipediaFallback = true
    private let enableInternetArchiveFallback = true

    /// Optional free keys — leave empty "" to skip a service, paste a key to enable it.
    private let lastFMAPIKey = ""        // Free non-commercial key: https://www.last.fm/api/account/create
    private let discogsUserToken = ""    // Free personal token: https://www.discogs.com/settings/developers
    private let fanartTVAPIKey = ""      // Free personal/project key: https://fanart.tv/get-an-api-key/

    // MARK: - Identity & Rate Limits

    private let userAgent = "DeckPlay/1.2 (https://github.com/abdelghafour25/DeckPlay-ios)"

    private enum RateLimitBucket: Hashable {
        case itunes
        case deezer
        case musicBrainz
        case audioDB
        case wikipedia
        case internetArchive
        case lastFM
        case discogs
        case fanartTV
    }

    private let minIntervals: [RateLimitBucket: TimeInterval] = [
        .itunes: 3.2,           // ~20 req/min total across storefronts
        .deezer: 0.4,
        .musicBrainz: 1.35,     // Strictly <= 1 req/sec average per IP
        .audioDB: 0.6,
        .wikipedia: 0.5,        // Compliant User-Agent allows 200 req/min
        .internetArchive: 0.6,
        .lastFM: 0.35,
        .discogs: 1.2,          // 60 req/min authenticated
        .fanartTV: 0.5
    ]

    private var nextAllowedRequest: [RateLimitBucket: Date] = [:]
    private var disabledProviders: Set<RateLimitBucket> = []
    private let session: URLSession

    // MARK: - Matching & Cleanup Helpers

    private let ignoredArtistTokens: Set<String> = [
        "el", "al", "la", "le", "les", "si", "dj", "mc",
        "cheb", "chab", "cheba", "chaba", "ben", "ait", "the", "and", "ft", "feat"
    ]

    private let musicContextKeywords: [String] = [
        "song", "single", "album", "track", "music", "ep", "mixtape", "rapper", "singer",
        "musician", "band", "chanson", "musique", "chanteur", "chanteuse", "rappeur",
        "أغنية", "اغنية", "ألبوم", "البوم", "موسيقى", "مغني", "مغنية", "رابر", "أغاني"
    ]

    private let lastFMPlaceholderHash = "2a96cbd8b46e442fc41c2b86b821562f"
    private let cleanupRegexes: [NSRegularExpression]

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        let patterns = [
            "^\\d{1,3}\\s*[\\-\\.)]+\\s*",
            "\\s*[\\|•].*$",
            "\\s*//.*$",
            "\\([^)]*(?:official|officiel|officielle|clip|lyric|lyrics|parole|paroles|audio|video|visualizer|exclusi[fv]|slowed|sped\\s*up|reverb|bass\\s*boost|hd|hq|4k|explicit|clean|live|remaster|version|prod\\.?|كليب|حصري|كلمات|أغنية|اغنية|رسمي|رسمية|الأصلية|لايف|مباشر)[^)]*\\)",
            "\\[[^\\]]*(?:official|officiel|officielle|clip|lyric|lyrics|parole|paroles|audio|video|visualizer|exclusi[fv]|slowed|sped\\s*up|reverb|bass\\s*boost|hd|hq|4k|explicit|clean|live|remaster|version|prod\\.?|كليب|حصري|كلمات|أغنية|اغنية|رسمي|رسمية|الأصلية|لايف|مباشر)[^\\]]*\\]",
            "\\s*\\((?:feat|ft|with)\\.?[^)]*\\)",
            "\\s*\\[(?:feat|ft|with)\\.?[^\\]]*\\]",
            "\\s+(?:feat|ft)\\.?\\s+.+$",
            "\\s*(?:[-–—]\\s*)?(?:clip\\s*officiel|video\\s*officiel|audio\\s*officiel|official\\s*(?:music\\s*)?(?:video|audio|lyric(?:s)?)|lyric(?:s)?\\s*video|visualizer|فيديو\\s*كليب|كليب\\s*رسمي|حصري[ااً]?\\s*\\d{0,4}|مع\\s*الكلمات|النسخة\\s*الأصلية|بدون\\s*[إا]يقاع).*$",
            "\\s*prod\\.?\\s*(?:by\\s+)?[^\\-\\|]+$"
        ]
        self.cleanupRegexes = patterns.compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }
    }

    // MARK: - Public Entry Point

    func fetchAndCacheCover(
        title: String,
        artist: String,
        destinationURL: URL
    ) async -> CoverFetchOutcome {
        if let existing = try? Data(contentsOf: destinationURL), isValidImageData(existing) {
            return .found(existing)
        }

        let cleanTitle = cleanQueryText(title)
        let cleanArtist = isGenericArtist(artist) ? "" : cleanQueryText(artist)
        guard !cleanTitle.isEmpty else { return .notFound }

        var sawRateLimit = false
        var sawNetworkError = false
        var discoveredReleaseGroupIDs: [String] = []

        func record(_ outcome: CoverFetchOutcome) -> Data? {
            switch outcome {
            case .found(let data):
                saveCover(data, to: destinationURL)
                return data
            case .rateLimited:
                sawRateLimit = true
            case .networkError:
                sawNetworkError = true
            case .notFound:
                break
            }
            return nil
        }

        // 1) iTunes Search API (US -> FR storefronts, song then album entity)
        if !useMusicBrainzOnly && !disabledProviders.contains(.itunes) {
            let primaryQuery = cleanArtist.isEmpty ? cleanTitle : "\(cleanArtist) \(cleanTitle)"
            var iTunesLimited = false

            for entity in ["song", "album"] {
                for country in ["US", "FR"] {
                    let res = await fetchFromITunes(
                        query: primaryQuery,
                        country: country,
                        entity: entity,
                        expectedTitle: cleanTitle,
                        expectedArtist: cleanArtist,
                        allowTitleOnlyExact: false
                    )
                    if let data = record(res) { return .found(data) }
                    if case .rateLimited = res {
                        iTunesLimited = true
                        break
                    }
                }
                if iTunesLimited { break }
            }

            let wordCount = cleanTitle.split(separator: " ").count
            if !iTunesLimited && !cleanArtist.isEmpty && (cleanTitle.count >= 6 || wordCount >= 2) {
                let res = await fetchFromITunes(
                    query: cleanTitle,
                    country: "US",
                    entity: "song",
                    expectedTitle: cleanTitle,
                    expectedArtist: cleanArtist,
                    allowTitleOnlyExact: true
                )
                if let data = record(res) { return .found(data) }
            }
        }

        // 2) Deezer Public API (temporary until January 2027 shutdown; auto-disables on 401/403/404/410/451)
        if !useMusicBrainzOnly && enableDeezerLegacyAPI && !disabledProviders.contains(.deezer) {
            let res = await fetchFromDeezer(title: cleanTitle, artist: cleanArtist)
            if let data = record(res) { return .found(data) }
        }

        // 3) MusicBrainz + Cover Art Archive (recording releases, then release-group fallback)
        if !disabledProviders.contains(.musicBrainz) {
            let (mbOutcome, rgIDs) = await fetchFromMusicBrainz(title: cleanTitle, artist: cleanArtist)
            discoveredReleaseGroupIDs = rgIDs
            if let data = record(mbOutcome) { return .found(data) }
        }

        // 4) Fanart.tv (optional free API key — reuses release-group MBIDs found above)
        if !useMusicBrainzOnly && !fanartTVAPIKey.isEmpty && !discoveredReleaseGroupIDs.isEmpty {
            let res = await fetchFromFanartTV(releaseGroupIDs: discoveredReleaseGroupIDs)
            if let data = record(res) { return .found(data) }
        }

        // 5) TheAudioDB (free test key "123" enabled by default; swap for supporter key if desired)
        if !useMusicBrainzOnly && !theAudioDBAPIKey.isEmpty && !cleanArtist.isEmpty && !disabledProviders.contains(.audioDB) {
            let res = await fetchFromTheAudioDB(title: cleanTitle, artist: cleanArtist)
            if let data = record(res) { return .found(data) }
        }

        // 6) Last.fm API (optional free non-commercial key)
        if !useMusicBrainzOnly && !lastFMAPIKey.isEmpty && !cleanArtist.isEmpty && !disabledProviders.contains(.lastFM) {
            let res = await fetchFromLastFM(title: cleanTitle, artist: cleanArtist)
            if let data = record(res) { return .found(data) }
        }

        // 7) Discogs API (optional free personal access token — strong for vinyl/cassette releases)
        if !useMusicBrainzOnly && !discogsUserToken.isEmpty && !disabledProviders.contains(.discogs) {
            let res = await fetchFromDiscogs(title: cleanTitle, artist: cleanArtist)
            if let data = record(res) { return .found(data) }
        }

        // 8) Wikipedia MediaWiki Action API (en -> fr -> ar, strict music-context check)
        if !useMusicBrainzOnly && enableWikipediaFallback && !disabledProviders.contains(.wikipedia) {
            let res = await fetchFromWikipedia(title: cleanTitle, artist: cleanArtist)
            if let data = record(res) { return .found(data) }
        }

        // 9) Internet Archive audio items (useful for classic Moroccan chaabi, Andalusian, Malhoun, Amazigh rips)
        if !useMusicBrainzOnly && enableInternetArchiveFallback && !disabledProviders.contains(.internetArchive) {
            let res = await fetchFromInternetArchive(title: cleanTitle, artist: cleanArtist)
            if let data = record(res) { return .found(data) }
        }

        if sawRateLimit { return .rateLimited }
        if sawNetworkError { return .networkError }
        return .notFound
    }

    // MARK: - 1. iTunes Search API

    private func fetchFromITunes(
        query: String,
        country: String,
        entity: String,
        expectedTitle: String,
        expectedArtist: String,
        allowTitleOnlyExact: Bool
    ) async -> CoverFetchOutcome {
        await reserveSlot(for: .itunes)

        guard let url = makeSafeURL(
            base: "https://itunes.apple.com/search",
            queryItems: [
                URLQueryItem(name: "term", value: query),
                URLQueryItem(name: "country", value: country),
                URLQueryItem(name: "media", value: "music"),
                URLQueryItem(name: "entity", value: entity),
                URLQueryItem(name: "limit", value: "10")
            ]
        ) else { return .notFound }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkError }
            if http.statusCode == 403 || http.statusCode == 429 || http.statusCode == 503 {
                return .rateLimited
            }
            guard (200...299).contains(http.statusCode) else { return .networkError }

            let decoded = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
            let candidates = decoded.results.filter { $0.artworkUrl100 != nil }

            let chosen = candidates.first { item in
                let candidateTitle = (entity == "album" ? item.collectionName : item.trackName) ?? item.collectionName ?? ""
                return matchesTrack(
                    candidateTitle: candidateTitle,
                    candidateArtist: item.artistName ?? "",
                    expectedTitle: expectedTitle,
                    expectedArtist: expectedArtist,
                    allowTitleOnlyExact: allowTitleOnlyExact
                )
            }

            guard var artURLString = chosen?.artworkUrl100 else { return .notFound }
            if artURLString.hasPrefix("http://") {
                artURLString = "https://" + artURLString.dropFirst("http://".count)
            }
            artURLString = artURLString.replacingOccurrences(of: "100x100bb", with: "600x600bb")

            return await downloadImage(from: artURLString)
        } catch {
            return .networkError
        }
    }

    // MARK: - 2. Deezer Public API (Legacy / Auto-Circuit-Breaker)

    private func fetchFromDeezer(title: String, artist: String) async -> CoverFetchOutcome {
        await reserveSlot(for: .deezer)

        let query = artist.isEmpty ? title : "\(artist) \(title)"
        guard let url = makeSafeURL(
            base: "https://api.deezer.com/search/track",
            queryItems: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "limit", value: "10")
            ]
        ) else { return .notFound }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkError }

            if [401, 403, 404, 410, 451].contains(http.statusCode) {
                disabledProviders.insert(.deezer)
                return .notFound
            }
            if http.statusCode == 429 || http.statusCode == 503 {
                return .rateLimited
            }
            guard (200...299).contains(http.statusCode) else { return .networkError }

            let decoded = try JSONDecoder().decode(DeezerSearchResponse.self, from: data)
            if let errorObj = decoded.error {
                // Quota error code 4 -> rateLimited; auth/shutdown errors -> disable for session.
                if errorObj.code == 4 { return .rateLimited }
                disabledProviders.insert(.deezer)
                return .notFound
            }

            let chosen = (decoded.data ?? []).first { item in
                matchesTrack(
                    candidateTitle: item.title ?? "",
                    candidateArtist: item.artist?.name ?? "",
                    expectedTitle: title,
                    expectedArtist: artist,
                    allowTitleOnlyExact: false
                )
            }

            guard let album = chosen?.album,
                  let artURL = album.coverXL ?? album.coverBig ?? album.coverMedium else {
                return .notFound
            }
            return await downloadImage(from: artURL)
        } catch {
            return .networkError
        }
    }

    // MARK: - 3. MusicBrainz + Cover Art Archive

    private func fetchFromMusicBrainz(
        title: String,
        artist: String
    ) async -> (CoverFetchOutcome, [String]) {
        let safeTitle = escapeLucene(title)
        let recQuery = artist.isEmpty
            ? "recording:\"\(safeTitle)\""
            : "recording:\"\(safeTitle)\" AND artist:\"\(escapeLucene(artist))\""

        var releaseIDs: [String] = []
        var releaseGroupIDs: [String] = []

        // Step A: search recordings -> try /release/{mbid}/front-500
        let recResult = await fetchMusicBrainzJSON(endpoint: "recording", query: recQuery)
        switch recResult {
        case .rateLimited:
            return (.rateLimited, [])
        case .networkError:
            return (.networkError, [])
        case .data(let data):
            if let decoded = try? JSONDecoder().decode(MBRecordingResponse.self, from: data) {
                var seenReleases = Set<String>()
                var seenGroups = Set<String>()
                for rec in decoded.recordings ?? [] {
                    let recArtist = (rec.artistCredit ?? []).compactMap(\.name).joined(separator: " ")
                    guard matchesTrack(
                        candidateTitle: rec.title ?? "",
                        candidateArtist: recArtist,
                        expectedTitle: title,
                        expectedArtist: artist,
                        allowTitleOnlyExact: false
                    ) else { continue }

                    for rel in rec.releases ?? [] {
                        if seenReleases.insert(rel.id).inserted, releaseIDs.count < 3 {
                            releaseIDs.append(rel.id)
                        }
                        if let rgID = rel.releaseGroup?.id, seenGroups.insert(rgID).inserted, releaseGroupIDs.count < 3 {
                            releaseGroupIDs.append(rgID)
                        }
                    }
                }
            }
        }

        for id in releaseIDs {
            let art = await downloadImage(from: "https://coverartarchive.org/release/\(id)/front-500")
            if case .found = art { return (art, releaseGroupIDs) }
            if case .rateLimited = art { return (.rateLimited, releaseGroupIDs) }
        }

        // Step B: search release-groups directly if no release cover was found
        if releaseGroupIDs.isEmpty {
            let rgQuery = artist.isEmpty
                ? "releasegroup:\"\(safeTitle)\""
                : "releasegroup:\"\(safeTitle)\" AND artist:\"\(escapeLucene(artist))\""
            let rgResult = await fetchMusicBrainzJSON(endpoint: "release-group", query: rgQuery)
            if case .data(let data) = rgResult,
               let decoded = try? JSONDecoder().decode(MBReleaseGroupResponse.self, from: data) {
                var seenGroups = Set<String>()
                for rg in decoded.releaseGroups ?? [] {
                    let rgArtist = (rg.artistCredit ?? []).compactMap(\.name).joined(separator: " ")
                    guard matchesTrack(
                        candidateTitle: rg.title ?? "",
                        candidateArtist: rgArtist,
                        expectedTitle: title,
                        expectedArtist: artist,
                        allowTitleOnlyExact: false
                    ) else { continue }
                    if seenGroups.insert(rg.id).inserted, releaseGroupIDs.count < 3 {
                        releaseGroupIDs.append(rg.id)
                    }
                }
            }
        }

        for rgID in releaseGroupIDs {
            let art = await downloadImage(from: "https://coverartarchive.org/release-group/\(rgID)/front-500")
            if case .found = art { return (art, releaseGroupIDs) }
            if case .rateLimited = art { return (.rateLimited, releaseGroupIDs) }
        }

        return (.notFound, releaseGroupIDs)
    }

    private enum MBJSONResult {
        case data(Data)
        case rateLimited
        case networkError
    }

    private func fetchMusicBrainzJSON(endpoint: String, query: String) async -> MBJSONResult {
        guard let url = makeSafeURL(
            base: "https://musicbrainz.org/ws/2/\(endpoint)/",
            queryItems: [
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "fmt", value: "json"),
                URLQueryItem(name: "limit", value: "5")
            ]
        ) else { return .networkError }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        for attempt in 0..<2 {
            await reserveSlot(for: .musicBrainz)
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return .networkError }
                if http.statusCode == 503 || http.statusCode == 429 {
                    if attempt == 0 {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        continue
                    }
                    return .rateLimited
                }
                guard (200...299).contains(http.statusCode) else { return .networkError }
                return .data(data)
            } catch {
                return .networkError
            }
        }
        return .rateLimited
    }

    // MARK: - 4. Fanart.tv (Optional Free Key — Uses MusicBrainz Release-Group MBIDs)

    private func fetchFromFanartTV(releaseGroupIDs: [String]) async -> CoverFetchOutcome {
        for rgID in releaseGroupIDs.prefix(2) {
            await reserveSlot(for: .fanartTV)
            guard let url = makeSafeURL(
                base: "https://webservice.fanart.tv/v3/music/albums/\(rgID)",
                queryItems: [URLQueryItem(name: "api_key", value: fanartTVAPIKey)]
            ) else { continue }

            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode == 404 { continue }
                if http.statusCode == 429 || http.statusCode == 503 { return .rateLimited }
                guard (200...299).contains(http.statusCode) else { continue }

                if let artURL = extractFanartAlbumCoverURL(from: data) {
                    let img = await downloadImage(from: artURL)
                    if case .found = img { return img }
                }
            } catch {
                return .networkError
            }
        }
        return .notFound
    }

    private func extractFanartAlbumCoverURL(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let covers = root["albumcover"] as? [[String: Any]],
           let first = covers.first?["url"] as? String {
            return first
        }
        if let albums = root["albums"] as? [String: Any] {
            for value in albums.values {
                if let albumDict = value as? [String: Any],
                   let covers = albumDict["albumcover"] as? [[String: Any]],
                   let first = covers.first?["url"] as? String {
                    return first
                }
            }
        }
        return nil
    }

    // MARK: - 5. TheAudioDB (Free Test Key "123")

    private func fetchFromTheAudioDB(title: String, artist: String) async -> CoverFetchOutcome {
        let queries: [(path: String, param: String)] = [
            ("searchtrack.php", "t"),
            ("searchalbum.php", "a")
        ]

        for entry in queries {
            await reserveSlot(for: .audioDB)
            guard let url = makeSafeURL(
                base: "https://www.theaudiodb.com/api/v1/json/\(theAudioDBAPIKey)/\(entry.path)",
                queryItems: [
                    URLQueryItem(name: "s", value: artist),
                    URLQueryItem(name: entry.param, value: title)
                ]
            ) else { continue }

            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return .networkError }
                if http.statusCode == 404 { continue }
                if http.statusCode == 429 || http.statusCode == 503 { return .rateLimited }
                guard (200...299).contains(http.statusCode) else { continue }

                if entry.path == "searchtrack.php" {
                    let decoded = try? JSONDecoder().decode(AudioDBTrackResponse.self, from: data)
                    if let match = decoded?.track?.first(where: {
                        matchesTrack(
                            candidateTitle: $0.strTrack ?? "",
                            candidateArtist: $0.strArtist ?? "",
                            expectedTitle: title,
                            expectedArtist: artist,
                            allowTitleOnlyExact: false
                        )
                    }), let artURL = match.strTrackThumb ?? match.strAlbumThumb, !artURL.isEmpty {
                        let img = await downloadImage(from: artURL)
                        if case .found = img { return img }
                    }
                } else {
                    let decoded = try? JSONDecoder().decode(AudioDBAlbumResponse.self, from: data)
                    if let match = decoded?.album?.first(where: {
                        matchesTrack(
                            candidateTitle: $0.strAlbum ?? "",
                            candidateArtist: $0.strArtist ?? "",
                            expectedTitle: title,
                            expectedArtist: artist,
                            allowTitleOnlyExact: false
                        )
                    }), let artURL = match.strAlbumThumb, !artURL.isEmpty {
                        let img = await downloadImage(from: artURL)
                        if case .found = img { return img }
                    }
                }
            } catch {
                return .networkError
            }
        }
        return .notFound
    }

    // MARK: - 6. Last.fm API (Optional Free Non-Commercial Key)

    private func fetchFromLastFM(title: String, artist: String) async -> CoverFetchOutcome {
        let calls: [(method: String, nameParam: String)] = [
            ("track.getInfo", "track"),
            ("album.getInfo", "album")
        ]

        for call in calls {
            await reserveSlot(for: .lastFM)
            guard let url = makeSafeURL(
                base: "https://ws.audioscrobbler.com/2.0/",
                queryItems: [
                    URLQueryItem(name: "method", value: call.method),
                    URLQueryItem(name: "api_key", value: lastFMAPIKey),
                    URLQueryItem(name: "artist", value: artist),
                    URLQueryItem(name: call.nameParam, value: title),
                    URLQueryItem(name: "autocorrect", value: "1"),
                    URLQueryItem(name: "format", value: "json")
                ]
            ) else { continue }

            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return .networkError }
                if http.statusCode == 429 || http.statusCode == 503 { return .rateLimited }
                guard (200...299).contains(http.statusCode) else { continue }

                let decoded = try? JSONDecoder().decode(LastFMResponse.self, from: data)
                let images = call.method == "track.getInfo"
                    ? decoded?.track?.album?.image
                    : decoded?.album?.image

                if let artURL = pickBestLastFMImage(from: images) {
                    let img = await downloadImage(from: artURL)
                    if case .found = img { return img }
                }
            } catch {
                return .networkError
            }
        }
        return .notFound
    }

    private func pickBestLastFMImage(from images: [LastFMImage]?) -> String? {
        guard let images else { return nil }
        for size in ["mega", "extralarge", "large"] {
            if let hit = images.first(where: { $0.size == size })?.text,
               !hit.isEmpty,
               !hit.contains(lastFMPlaceholderHash) {
                return hit
            }
        }
        return nil
    }

    // MARK: - 7. Discogs API (Optional Free Personal Access Token)

    private func fetchFromDiscogs(title: String, artist: String) async -> CoverFetchOutcome {
        await reserveSlot(for: .discogs)

        let query = artist.isEmpty ? title : "\(artist) \(title)"
        guard let url = makeSafeURL(
            base: "https://api.discogs.com/database/search",
            queryItems: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "type", value: "release"),
                URLQueryItem(name: "per_page", value: "8")
            ]
        ) else { return .notFound }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.discogs.v2.discogs+json", forHTTPHeaderField: "Accept")
        request.setValue("Discogs token=\(discogsUserToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkError }
            if http.statusCode == 401 {
                disabledProviders.insert(.discogs)
                return .notFound
            }
            if http.statusCode == 429 || http.statusCode == 503 { return .rateLimited }
            guard (200...299).contains(http.statusCode) else { return .networkError }

            let decoded = try JSONDecoder().decode(DiscogsSearchResponse.self, from: data)
            let chosen = (decoded.results ?? []).first { item in
                guard let img = item.coverImage, !img.isEmpty, !img.lowercased().contains("spacer.gif") else {
                    return false
                }
                let rawTitle = item.title ?? ""
                let parts = rawTitle.components(separatedBy: " - ")
                let candArtist = parts.count >= 2 ? parts[0] : ""
                let candTitle = parts.count >= 2 ? parts.dropFirst().joined(separator: " - ") : rawTitle
                return matchesTrack(
                    candidateTitle: candTitle,
                    candidateArtist: candArtist,
                    expectedTitle: title,
                    expectedArtist: artist,
                    allowTitleOnlyExact: false
                )
            }

            guard let artURL = chosen?.coverImage else { return .notFound }
            return await downloadImage(from: artURL)
        } catch {
            return .networkError
        }
    }

    // MARK: - 8. Wikipedia MediaWiki Action API (en -> fr -> ar)

    private func fetchFromWikipedia(title: String, artist: String) async -> CoverFetchOutcome {
        let wikis = containsArabic(title + artist)
            ? ["ar.wikipedia.org", "fr.wikipedia.org", "en.wikipedia.org"]
            : ["en.wikipedia.org", "fr.wikipedia.org", "ar.wikipedia.org"]

        let searchQuery = artist.isEmpty ? title : "\(title) \(artist)"

        for host in wikis {
            await reserveSlot(for: .wikipedia)
            guard let url = makeSafeURL(
                base: "https://\(host)/w/api.php",
                queryItems: [
                    URLQueryItem(name: "action", value: "query"),
                    URLQueryItem(name: "generator", value: "search"),
                    URLQueryItem(name: "gsrsearch", value: searchQuery),
                    URLQueryItem(name: "gsrlimit", value: "3"),
                    URLQueryItem(name: "prop", value: "pageimages|extracts"),
                    URLQueryItem(name: "exintro", value: "1"),
                    URLQueryItem(name: "exchars", value: "260"),
                    URLQueryItem(name: "explaintext", value: "1"),
                    URLQueryItem(name: "exlimit", value: "3"),
                    URLQueryItem(name: "piprop", value: "thumbnail"),
                    URLQueryItem(name: "pithumbsize", value: "500"),
                    URLQueryItem(name: "format", value: "json"),
                    URLQueryItem(name: "formatversion", value: "2")
                ]
            ) else { continue }

            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return .networkError }
                if http.statusCode == 429 || http.statusCode == 503 {
                    if let retryStr = http.value(forHTTPHeaderField: "Retry-After"),
                       let retrySecs = Double(retryStr), retrySecs <= 10 {
                        nextAllowedRequest[.wikipedia] = Date().addingTimeInterval(retrySecs)
                    }
                    return .rateLimited
                }
                guard (200...299).contains(http.statusCode) else { continue }

                let decoded = try? JSONDecoder().decode(WikiResponse.self, from: data)
                let pages = decoded?.query?.pages ?? []

                let normExpectedTitle = normalizeForComparison(title)
                let normExpectedArtist = normalizeForComparison(artist)

                let best = pages.first { page in
                    guard let thumb = page.thumbnail?.source else { return false }
                    let lowerThumb = thumb.lowercased()
                    if lowerThumb.hasSuffix(".svg") ||
                        lowerThumb.contains("flag") ||
                        lowerThumb.contains("coat_of_arms") ||
                        lowerThumb.contains("disambig") ||
                        lowerThumb.contains("commons-logo") {
                        return false
                    }

                    let pageTitle = page.title ?? ""
                    let cleanPageTitle = cleanQueryText(
                        pageTitle.replacingOccurrences(of: "\\s*\\([^)]*\\)$", with: "", options: .regularExpression)
                    )
                    let normPageTitle = normalizeForComparison(cleanPageTitle)
                    let titleOk = !normExpectedTitle.isEmpty && (
                        normPageTitle == normExpectedTitle ||
                        (normExpectedTitle.count >= 5 && normPageTitle.contains(normExpectedTitle))
                    )
                    guard titleOk else { return false }

                    let combined = normalizeForComparison("\(pageTitle) \(page.extract ?? "")")
                    let hasMusicContext = musicContextKeywords.contains { combined.contains(normalizeForComparison($0)) }
                    let artistMentioned = !normExpectedArtist.isEmpty && combined.contains(normExpectedArtist)
                    return hasMusicContext && (normExpectedArtist.isEmpty || artistMentioned)
                }

                if let artURL = best?.thumbnail?.source {
                    let img = await downloadImage(from: artURL)
                    if case .found = img { return img }
                }
            } catch {
                return .networkError
            }
        }
        return .notFound
    }

    // MARK: - 9. Internet Archive (Classic / Cassette / Live Uploads)

    private func fetchFromInternetArchive(title: String, artist: String) async -> CoverFetchOutcome {
        await reserveSlot(for: .internetArchive)

        let q: String
        if !artist.isEmpty {
            q = "title:(\"\(escapeLucene(title))\") AND creator:(\"\(escapeLucene(artist))\") AND mediatype:audio"
        } else {
            q = "title:(\"\(escapeLucene(title))\") AND mediatype:audio"
        }

        guard let url = makeSafeURL(
            base: "https://archive.org/advancedsearch.php",
            queryItems: [
                URLQueryItem(name: "q", value: q),
                URLQueryItem(name: "fl[]", value: "identifier"),
                URLQueryItem(name: "fl[]", value: "title"),
                URLQueryItem(name: "fl[]", value: "creator"),
                URLQueryItem(name: "rows", value: "6"),
                URLQueryItem(name: "output", value: "json")
            ]
        ) else { return .notFound }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkError }
            if http.statusCode == 429 || http.statusCode == 503 { return .rateLimited }
            guard (200...299).contains(http.statusCode) else { return .networkError }

            let decoded = try JSONDecoder().decode(ArchiveSearchResponse.self, from: data)
            let docs = decoded.response?.docs ?? []

            for doc in docs {
                guard matchesTrack(
                    candidateTitle: doc.title?.joinedText ?? "",
                    candidateArtist: doc.creator?.joinedText ?? "",
                    expectedTitle: title,
                    expectedArtist: artist,
                    allowTitleOnlyExact: false
                ) else { continue }

                let imgURL = "https://archive.org/services/img/\(doc.identifier)"
                let img = await downloadImage(from: imgURL, rejectRedirectContaining: "notfound")
                if case .found = img { return img }
            }
            return .notFound
        } catch {
            return .networkError
        }
    }

    // MARK: - Shared Networking, Matching & Text Normalization

    private func downloadImage(
        from rawURL: String,
        rejectRedirectContaining forbiddenSubstring: String? = nil
    ) async -> CoverFetchOutcome {
        var urlString = rawURL
        if urlString.hasPrefix("http://") {
            urlString = "https://" + urlString.dropFirst("http://".count)
        }
        guard let url = URL(string: urlString) else { return .notFound }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkError }
            if http.statusCode == 404 { return .notFound }
            if http.statusCode == 429 || http.statusCode == 503 { return .rateLimited }
            guard (200...299).contains(http.statusCode) else { return .notFound }

            if let forbidden = forbiddenSubstring,
               let finalURL = http.url?.absoluteString.lowercased(),
               finalURL.contains(forbidden.lowercased()) {
                return .notFound
            }
            if let mime = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               mime.contains("svg") || mime.contains("gif") {
                return .notFound
            }
            guard isValidImageData(data) else { return .notFound }
            return .found(data)
        } catch {
            return .networkError
        }
    }

    private func reserveSlot(for bucket: RateLimitBucket) async {
        let interval = minIntervals[bucket] ?? 0.5
        let now = Date()
        let earliest = nextAllowedRequest[bucket] ?? .distantPast
        let scheduled = max(now, earliest)
        nextAllowedRequest[bucket] = scheduled.addingTimeInterval(interval)
        let delay = scheduled.timeIntervalSince(now)
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func makeSafeURL(base: String, queryItems: [URLQueryItem]) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        components.queryItems = queryItems
        if let encoded = components.percentEncodedQuery {
            components.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url
    }

    private func matchesTrack(
        candidateTitle: String,
        candidateArtist: String,
        expectedTitle: String,
        expectedArtist: String,
        allowTitleOnlyExact: Bool
    ) -> Bool {
        let normExpectedTitle = normalizeForComparison(expectedTitle)
        let normExpectedArtist = normalizeForComparison(expectedArtist)
        let normTitle = normalizeForComparison(candidateTitle)
        let normArtist = normalizeForComparison(candidateArtist)

        let expectedTitleWords = Set(normExpectedTitle.split(separator: " ").map(String.init))
        let titleWords = Set(normTitle.split(separator: " ").map(String.init))
        let titleOverlap = expectedTitleWords.isEmpty ? 0.0 :
            Double(expectedTitleWords.intersection(titleWords).count) / Double(expectedTitleWords.count)

        let titleExact = !normExpectedTitle.isEmpty && normTitle == normExpectedTitle
        let titleMatches = titleExact ||
            (!normExpectedTitle.isEmpty && normTitle.contains(normExpectedTitle)) ||
            (!normTitle.isEmpty && normTitle.count >= 5 && normExpectedTitle.contains(normTitle)) ||
            (expectedTitleWords.count >= 2 && titleOverlap >= 0.6)

        guard titleMatches else { return false }

        if normExpectedArtist.isEmpty {
            return titleExact || normExpectedTitle.count >= 8
        }

        let expectedArtistWords = Set(
            normExpectedArtist.split(separator: " ")
                .map(String.init)
                .filter { $0.count >= 3 && !ignoredArtistTokens.contains($0) }
        )
        let artistWords = Set(
            normArtist.split(separator: " ")
                .map(String.init)
                .filter { $0.count >= 3 && !ignoredArtistTokens.contains($0) }
        )
        let artistMatches =
            (!normArtist.isEmpty && normArtist.contains(normExpectedArtist)) ||
            (!normArtist.isEmpty && normArtist.count >= 3 && normExpectedArtist.contains(normArtist)) ||
            (!expectedArtistWords.isEmpty && !expectedArtistWords.intersection(artistWords).isEmpty)

        if artistMatches { return true }

        if allowTitleOnlyExact {
            return titleExact && (normExpectedTitle.count >= 10 || expectedTitleWords.count >= 2)
        }
        return false
    }

    private func saveCover(_ data: Data, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func isValidImageData(_ data: Data) -> Bool {
        data.count > 1024 && UIImage(data: data) != nil
    }

    private func isGenericArtist(_ value: String) -> Bool {
        let lowered = normalizeForComparison(value)
        return lowered.isEmpty ||
            lowered == "unknown artist" ||
            lowered == "local audio" ||
            lowered == "unknown" ||
            lowered == "various artists"
    }

    private func containsArabic(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) }
    }

    private func escapeLucene(_ input: String) -> String {
        let specials = CharacterSet(charactersIn: "+-&|!(){}[]^\"~*?:\\/")
        let cleaned = input.unicodeScalars.map { specials.contains($0) ? " " : String($0) }.joined()
        return cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func cleanArabicMarks(_ input: String) -> String {
        let filtered = input.unicodeScalars.filter { v in
            !(v.value == 0x0640 || v.value == 0x0670 || (0x064B...0x065F).contains(v.value))
        }
        return String(String.UnicodeScalarView(filtered))
    }

    private func normalizeForComparison(_ raw: String) -> String {
        var s = cleanArabicMarks(raw)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .lowercased()
        s = s.replacingOccurrences(of: "أ", with: "ا")
            .replacingOccurrences(of: "إ", with: "ا")
            .replacingOccurrences(of: "آ", with: "ا")
            .replacingOccurrences(of: "ى", with: "ي")
            .replacingOccurrences(of: "ة", with: "ه")
        let scalars = s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(scalars)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func cleanQueryText(_ raw: String) -> String {
        var text = cleanArabicMarks(raw).replacingOccurrences(of: "_", with: " ")
        for regex in cleanupRegexes {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " ")
        }
        return text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

// MARK: - API Response Models

private struct ITunesSearchResponse: Decodable {
    let results: [ITunesTrack]
}

private struct ITunesTrack: Decodable {
    let artworkUrl100: String?
    let trackName: String?
    let collectionName: String?
    let artistName: String?
}

private struct DeezerSearchResponse: Decodable {
    let data: [DeezerTrack]?
    let error: DeezerError?
}

private struct DeezerError: Decodable {
    let code: Int?
}

private struct DeezerTrack: Decodable {
    let title: String?
    let artist: DeezerArtist?
    let album: DeezerAlbum?
}

private struct DeezerArtist: Decodable {
    let name: String?
}

private struct DeezerAlbum: Decodable {
    let coverMedium: String?
    let coverBig: String?
    let coverXL: String?

    enum CodingKeys: String, CodingKey {
        case coverMedium = "cover_medium"
        case coverBig = "cover_big"
        case coverXL = "cover_xl"
    }
}

private struct MBRecordingResponse: Decodable {
    let recordings: [MBRecording]?
}

private struct MBRecording: Decodable {
    let title: String?
    let artistCredit: [MBArtistCredit]?
    let releases: [MBRelease]?

    enum CodingKeys: String, CodingKey {
        case title
        case artistCredit = "artist-credit"
        case releases
    }
}

private struct MBReleaseGroupResponse: Decodable {
    let releaseGroups: [MBReleaseGroupEntry]?

    enum CodingKeys: String, CodingKey {
        case releaseGroups = "release-groups"
    }
}

private struct MBReleaseGroupEntry: Decodable {
    let id: String
    let title: String?
    let artistCredit: [MBArtistCredit]?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case artistCredit = "artist-credit"
    }
}

private struct MBArtistCredit: Decodable {
    let name: String?
}

private struct MBRelease: Decodable {
    let id: String
    let releaseGroup: MBReleaseGroupRef?

    enum CodingKeys: String, CodingKey {
        case id
        case releaseGroup = "release-group"
    }
}

private struct MBReleaseGroupRef: Decodable {
    let id: String
}

private struct AudioDBTrackResponse: Decodable {
    let track: [AudioDBTrack]?
}

private struct AudioDBTrack: Decodable {
    let strTrack: String?
    let strArtist: String?
    let strTrackThumb: String?
    let strAlbumThumb: String?
}

private struct AudioDBAlbumResponse: Decodable {
    let album: [AudioDBAlbum]?
}

private struct AudioDBAlbum: Decodable {
    let strAlbum: String?
    let strArtist: String?
    let strAlbumThumb: String?
}

private struct LastFMResponse: Decodable {
    let track: LastFMTrack?
    let album: LastFMAlbum?
}

private struct LastFMTrack: Decodable {
    let album: LastFMAlbum?
}

private struct LastFMAlbum: Decodable {
    let image: [LastFMImage]?
}

private struct LastFMImage: Decodable {
    let text: String
    let size: String

    enum CodingKeys: String, CodingKey {
        case text = "#text"
        case size
    }
}

private struct DiscogsSearchResponse: Decodable {
    let results: [DiscogsResult]?
}

private struct DiscogsResult: Decodable {
    let title: String?
    let coverImage: String?

    enum CodingKeys: String, CodingKey {
        case title
        case coverImage = "cover_image"
    }
}

private struct WikiResponse: Decodable {
    let query: WikiQuery?
}

private struct WikiQuery: Decodable {
    let pages: [WikiPage]?
}

private struct WikiPage: Decodable {
    let title: String?
    let extract: String?
    let thumbnail: WikiThumbnail?
}

private struct WikiThumbnail: Decodable {
    let source: String
}

private struct ArchiveSearchResponse: Decodable {
    let response: ArchiveSearchBody?
}

private struct ArchiveSearchBody: Decodable {
    let docs: [ArchiveDoc]?
}

private struct ArchiveDoc: Decodable {
    let identifier: String
    let title: StringOrArray?
    let creator: StringOrArray?
}

private struct StringOrArray: Decodable {
    let values: [String]
    var joinedText: String { values.joined(separator: " ") }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            self.values = [single]
        } else if let list = try? container.decode([String].self) {
            self.values = list
        } else {
            self.values = []
        }
    }
}
