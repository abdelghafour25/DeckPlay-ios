import SwiftUI
import UniformTypeIdentifiers

private enum LibrarySortOption: String, CaseIterable {
    case title = "Title"
    case artist = "Artist"
    case format = "Format"
}

struct ContentView: View {
    @EnvironmentObject private var player: AudioPlayerManager
    @State private var selectedTab = 0
    @State private var showImporter = false
    @State private var showURLImporter = false
    @State private var editingTrack: Track?
    @State private var searchText = ""
    @State private var sortOption: LibrarySortOption = .title

    private var filteredTracks: [Track] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base: [Track]
        if query.isEmpty {
            base = player.tracks
        } else {
            base = player.tracks.filter {
                $0.title.lowercased().contains(query) ||
                $0.artist.lowercased().contains(query) ||
                $0.fileExtension.lowercased().contains(query)
            }
        }

        switch sortOption {
        case .title:
            return base.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .artist:
            return base.sorted {
                let cmp = $0.artist.localizedCaseInsensitiveCompare($1.artist)
                if cmp == .orderedSame {
                    return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                }
                return cmp == .orderedAscending
            }
        case .format:
            return base.sorted {
                let cmp = $0.fileExtension.localizedCaseInsensitiveCompare($1.fileExtension)
                if cmp == .orderedSame {
                    return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                }
                return cmp == .orderedAscending
            }
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            playerTab
                .tabItem {
                    Label("Player", systemImage: "play.circle.fill")
                }
                .tag(0)

            libraryTab
                .tabItem {
                    Label("Library", systemImage: "music.note.list")
                }
                .tag(1)

            queueTab
                .tabItem {
                    Label("Deck Queue", systemImage: "shuffle")
                }
                .tag(2)

        }
        .preferredColorScheme(.dark)
        .tint(DeckTheme.crimson)
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                player.importFiles(from: urls)
            }
        }
        .sheet(isPresented: $showURLImporter) {
            AudioURLImportSheet()
                .environmentObject(player)
                .preferredColorScheme(.dark)
        }
        .sheet(item: $editingTrack) { track in
            TrackMetadataEditSheet(track: track)
                .environmentObject(player)
                .preferredColorScheme(.dark)
        }
        .alert("DeckPlay", isPresented: Binding(
            get: { player.statusMessage != nil },
            set: { if !$0 { player.statusMessage = nil } }
        )) {
            Button("OK", role: .cancel) { player.statusMessage = nil }
        } message: {
            Text(player.statusMessage ?? "")
        }
    }

    @ViewBuilder
    private func trackMetadataMenuItems(for track: Track, includeDelete: Bool = false) -> some View {
        Button {
            editingTrack = track
        } label: {
            Label("Edit Title & Artist", systemImage: "pencil")
        }

        Button {
            player.swapTitleAndArtist(for: track, refetchCover: false)
        } label: {
            Label("Swap Title ↔ Artist", systemImage: "arrow.left.arrow.right")
        }

        Button {
            player.swapTitleAndArtist(for: track, refetchCover: true)
        } label: {
            Label("Swap & Refetch Cover", systemImage: "photo.badge.arrow.down")
        }

        if player.hasMetadataOverride(for: track.id) {
            Button {
                player.resetTrackMetadataOverride(for: track)
            } label: {
                Label("Reset to Automatic Tags", systemImage: "arrow.uturn.backward")
            }
        }

        if includeDelete {
            Divider()
            Button(role: .destructive) {
                player.deleteTrack(track)
            } label: {
                Label("Delete Track", systemImage: "trash")
            }
        }
    }

    // MARK: - Player Tab (Apple Music Style + Playing-Card Palette)

    private var playerTab: some View {
        let currentImg = player.currentTrack.flatMap { player.artworkMap[$0.id] }

        return GeometryReader { geo in
            let safeWidth = max(geo.size.width, 1)
            let safeHeight = max(geo.size.height, 1)
            let artSide = min(max(safeWidth - 48, 200), max(safeHeight * 0.42, 200), 348)

            Group {
                if let track = player.currentTrack {
                    VStack(spacing: 0) {
                        // Subtle top header bar
                        HStack(spacing: 10) {
                            HStack(spacing: 6) {
                                Image(systemName: "suit.diamond.fill")
                                    .font(.caption2)
                                    .foregroundStyle(DeckTheme.crimson)
                                Text("DECKPLAY")
                                    .font(.caption2.weight(.bold))
                                    .tracking(2.0)
                                    .foregroundStyle(DeckTheme.cream.opacity(0.78))
                            }

                            Spacer()

                            Menu {
                                trackMetadataMenuItems(for: track, includeDelete: false)
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(DeckTheme.cream)
                                    .frame(width: 34, height: 34)
                                    .background(DeckTheme.cream.opacity(0.12))
                                    .clipShape(Circle())
                            }

                            Button {
                                showImporter = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(DeckTheme.cream)
                                    .frame(width: 34, height: 34)
                                    .background(DeckTheme.cream.opacity(0.12))
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 22)
                        .padding(.top, 10)

                        Spacer(minLength: 14)

                        // Hero artwork with spring scale animation when paused/playing
                        TrackArtworkView(
                            image: currentImg,
                            cornerRadius: 20
                        )
                        .frame(width: artSide, height: artSide)
                        .scaleEffect(player.isPlaying ? 1.0 : 0.90)
                        .shadow(color: .black.opacity(player.isPlaying ? 0.55 : 0.30), radius: player.isPlaying ? 26 : 12, y: player.isPlaying ? 14 : 6)
                        .animation(.spring(response: 0.42, dampingFraction: 0.72), value: player.isPlaying)

                        Spacer(minLength: 22)

                        // Left-aligned Apple Music-style title, artist & subtle deck badges
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(track.title)
                                        .font(.title2.bold())
                                        .foregroundStyle(DeckTheme.cream)
                                        .lineLimit(2)

                                    Text(track.artist)
                                        .font(.title3.weight(.medium))
                                        .foregroundStyle(DeckTheme.cream.opacity(0.76))
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 8)

                                Text(track.fileExtension)
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(DeckTheme.crimson.opacity(0.22))
                                    .foregroundStyle(DeckTheme.crimsonSoft)
                                    .overlay {
                                        Capsule().strokeBorder(DeckTheme.crimson.opacity(0.38), lineWidth: 0.7)
                                    }
                                    .clipShape(Capsule())
                                    .padding(.top, 4)
                            }

                            HStack(spacing: 6) {
                                Image(systemName: "rectangle.stack.fill")
                                    .font(.caption2)
                                    .foregroundStyle(DeckTheme.crimsonSoft)
                                Text("Card \(player.currentIndex + 1) of \(player.shuffleQueue.count)")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(DeckTheme.cream.opacity(0.72))
                                if !player.playbackDiagnostic.isEmpty {
                                    Text("• \(player.playbackDiagnostic)")
                                        .font(.caption2)
                                        .foregroundStyle(DeckTheme.cream.opacity(0.60))
                                        .lineLimit(1)
                                }
                                if player.isFetchingCovers && currentImg == nil {
                                    Text("• Finding cover…")
                                        .font(.caption)
                                        .foregroundStyle(DeckTheme.cream.opacity(0.72))
                                }
                            }
                            .padding(.top, 2)
                        }
                        .padding(.horizontal, 24)

                        // Interactive Apple Music-style scrubber
                        DeckProgressBar(
                            currentTime: player.currentTime,
                            duration: player.duration,
                            onSeekStart: { player.isSeeking = true },
                            onSeekCommit: { target in
                                player.seek(to: target)
                                player.isSeeking = false
                            }
                        )
                        .padding(.horizontal, 24)
                        .padding(.top, 18)

                        // Main playback transport controls
                        HStack(spacing: 42) {
                            Button {
                                player.previousTrack()
                            } label: {
                                Image(systemName: "backward.fill")
                                    .font(.system(size: 30, weight: .semibold))
                                    .foregroundStyle(DeckTheme.cream)
                                    .frame(width: 52, height: 52)
                            }
                            .buttonStyle(.plain)

                            Button {
                                player.togglePlayPause()
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(DeckTheme.cream)
                                        .frame(width: 72, height: 72)
                                        .shadow(color: DeckTheme.crimson.opacity(0.30), radius: 14, y: 6)

                                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: 28, weight: .bold))
                                        .foregroundStyle(DeckTheme.navyBg)
                                        .offset(x: player.isPlaying ? 0 : 2)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                player.nextTrack()
                            } label: {
                                Image(systemName: "forward.fill")
                                    .font(.system(size: 30, weight: .semibold))
                                    .foregroundStyle(DeckTheme.cream)
                                    .frame(width: 52, height: 52)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 18)

                        Spacer(minLength: 16)

                        // Bottom utility pill row (Shuffle Deck, Reshuffle Remaining, AirPods/AirPlay)
                        HStack(spacing: 14) {
                            Button {
                                player.dealNewShuffleAndPlay()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "shuffle")
                                    Text("New Deck")
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DeckTheme.cream)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(DeckTheme.cream.opacity(0.12))
                                .overlay {
                                    Capsule().strokeBorder(DeckTheme.cardBorder, lineWidth: 0.7)
                                }
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                player.reshuffleRemaining()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                    Text("Reshuffle")
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DeckTheme.cream)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(DeckTheme.cream.opacity(0.12))
                                .overlay {
                                    Capsule().strokeBorder(DeckTheme.cardBorder, lineWidth: 0.7)
                                }
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)

                            Spacer()

                            AirPlayRoutePicker()
                                .frame(width: 38, height: 38)
                                .background(DeckTheme.cream.opacity(0.12))
                                .overlay {
                                    Circle().strokeBorder(DeckTheme.cardBorder, lineWidth: 0.7)
                                }
                                .clipShape(Circle())
                        }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 18)
                    }
                    .frame(width: safeWidth, height: safeHeight, alignment: .top)
                } else {
                    VStack(spacing: 20) {
                        DeckCardPlaceholder()
                            .frame(width: 150, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .shadow(color: .black.opacity(0.4), radius: 18, y: 8)

                        VStack(spacing: 6) {
                            Text("Your Deck Is Empty")
                                .font(.title2.bold())
                                .foregroundStyle(DeckTheme.cream)
                            Text("Import MP3, FLAC, M4A, WAV, OGG, Opus, WMA, or video-audio files from Files, or browse YouTube online.")
                                .font(.subheadline)
                                .foregroundStyle(DeckTheme.creamMuted)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 36)
                        }

                        Button {
                            showImporter = true
                        } label: {
                            Label("Import Audio Files", systemImage: "plus.circle.fill")
                                .font(.headline)
                                .foregroundStyle(DeckTheme.cream)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 12)
                                .background(DeckTheme.crimson)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(width: safeWidth, height: safeHeight, alignment: .center)
                }
            }
            .frame(width: safeWidth, height: safeHeight)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            DeckAmbientBackdrop(image: currentImg)
                .ignoresSafeArea()
        }
    }

    // MARK: - Library Tab

    private var libraryTab: some View {
        NavigationStack {
            List {
                if player.isFetchingCovers && player.pendingCoverCount > 0 {
                    HStack(spacing: 10) {
                        ProgressView()
                            .tint(DeckTheme.crimsonSoft)
                            .scaleEffect(0.85)
                        Text("Fetching album covers (\(player.pendingCoverCount) left)…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DeckTheme.creamMuted)
                        Spacer()
                    }
                    .listRowBackground(DeckTheme.navySurface.opacity(0.65))
                    .listRowSeparator(.hidden)
                }

                if filteredTracks.isEmpty {
                    ContentUnavailableView(
                        "Library Empty",
                        systemImage: "folder.badge.plus",
                        description: Text("Tap + to import files, tap the link icon to download a direct audio URL, or copy files into On My iPhone → DeckPlay → Music.")
                    )
                    .foregroundStyle(DeckTheme.creamMuted)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(filteredTracks) { track in
                        let isCurrent = player.currentTrack?.id == track.id
                        Button {
                            player.playTrackFromLibrary(track)
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    TrackArtworkView(
                                        image: player.artworkMap[track.id],
                                        cornerRadius: 10
                                    )
                                    .frame(width: 50, height: 50)

                                    if isCurrent {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color.black.opacity(0.45))
                                            .frame(width: 50, height: 50)
                                        EqualizerBarsView(isPlaying: player.isPlaying)
                                    }
                                }

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(track.title)
                                        .font(.body.weight(isCurrent ? .semibold : .regular))
                                        .foregroundStyle(isCurrent ? DeckTheme.crimsonSoft : DeckTheme.cream)
                                        .lineLimit(1)

                                    HStack(spacing: 6) {
                                        Text(track.artist)
                                            .font(.caption)
                                            .foregroundStyle(DeckTheme.creamMuted)
                                            .lineLimit(1)

                                        Text(track.fileExtension)
                                            .font(.system(size: 9, weight: .bold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(DeckTheme.navyElevated)
                                            .foregroundStyle(DeckTheme.creamMuted)
                                            .clipShape(Capsule())
                                    }
                                }

                                Spacer(minLength: 6)

                                if let dur = player.durationMap[track.id], dur > 0 {
                                    Text(formatTrackTime(dur))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(DeckTheme.creamMuted)
                                }
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            trackMetadataMenuItems(for: track, includeDelete: true)
                        }
                        .listRowBackground(isCurrent ? DeckTheme.navySurface.opacity(0.75) : Color.clear)
                        .listRowSeparatorTint(DeckTheme.cream.opacity(0.08))
                    }
                    .onDelete { offsets in
                        let toDelete = offsets.map { filteredTracks[$0] }
                        toDelete.forEach { player.deleteTrack($0) }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(DeckTheme.navyBg.ignoresSafeArea())
            .searchable(text: $searchText, prompt: "Search title, artist, format")
            .navigationTitle("Library (\(player.tracks.count))")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Section("Sort By") {
                            ForEach(LibrarySortOption.allCases, id: \.self) { option in
                                Button {
                                    sortOption = option
                                } label: {
                                    if sortOption == option {
                                        Label(option.rawValue, systemImage: "checkmark")
                                    } else {
                                        Text(option.rawValue)
                                    }
                                }
                            }
                        }

                        Section("Filename Order") {
                            ForEach(FilenameOrder.allCases) { order in
                                Button {
                                    player.setFilenameOrder(order)
                                } label: {
                                    if player.filenameOrder == order {
                                        Label(order.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(order.displayName)
                                    }
                                }
                            }
                        }

                        Section {
                            Button {
                                player.scanLibrary()
                            } label: {
                                Label("Rescan Library", systemImage: "arrow.clockwise")
                            }
                            Button {
                                player.retryMissingCovers()
                            } label: {
                                Label("Fetch Missing Covers", systemImage: "photo.on.rectangle.angled")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(DeckTheme.cream)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showURLImporter = true
                    } label: {
                        Image(systemName: "link.badge.plus")
                            .foregroundStyle(DeckTheme.cream)
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Image(systemName: "plus")
                            .foregroundStyle(DeckTheme.crimsonSoft)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                MiniPlayerBar {
                    selectedTab = 0
                }
            }
        }
    }

    // MARK: - Queue Tab

    private var queueTab: some View {
        let total = max(player.shuffleQueue.count, 1)
        let dealt = min(player.currentIndex + (player.currentTrack == nil ? 0 : 1), player.shuffleQueue.count)
        let ratio = player.shuffleQueue.isEmpty ? 0 : Double(dealt) / Double(total)

        return NavigationStack {
            List {
                // Playing-card deck progress summary card
                if !player.shuffleQueue.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("CURRENT SHUFFLE CYCLE")
                                        .font(.caption2.weight(.bold))
                                        .tracking(1.4)
                                        .foregroundStyle(DeckTheme.crimsonSoft)
                                    Text("\(dealt) of \(player.shuffleQueue.count) cards dealt")
                                        .font(.headline)
                                        .foregroundStyle(DeckTheme.cream)
                                }
                                Spacer()
                                Image(systemName: "suit.spade.fill")
                                    .font(.title3)
                                    .foregroundStyle(DeckTheme.cream.opacity(0.35))
                            }

                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(DeckTheme.cream.opacity(0.14))
                                    Capsule()
                                        .fill(
                                            LinearGradient(
                                                colors: [DeckTheme.crimson, DeckTheme.crimsonSoft],
                                                startPoint: .leading,
                                                endPoint: .trailing
                                            )
                                        )
                                        .frame(width: max(0, geo.size.width * ratio))
                                }
                            }
                            .frame(height: 6)

                            HStack(spacing: 10) {
                                Button {
                                    player.dealNewShuffleAndPlay()
                                } label: {
                                    Label("New Deck", systemImage: "shuffle")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(DeckTheme.cream)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(DeckTheme.crimson)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    player.reshuffleRemaining()
                                } label: {
                                    Label("Reshuffle Left", systemImage: "arrow.triangle.2.circlepath")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(DeckTheme.cream)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(DeckTheme.navyElevated)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(14)
                        .background(DeckTheme.navySurface)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(DeckTheme.cardBorderStrong, lineWidth: 0.8)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                }

                if let current = player.currentTrack {
                    Section {
                        queueRow(current, badge: "NOW", isCurrent: true)
                            .contextMenu {
                                trackMetadataMenuItems(for: current, includeDelete: false)
                            }
                    } header: {
                        Text("Now Playing")
                            .foregroundStyle(DeckTheme.creamMuted)
                    }
                    .listRowBackground(DeckTheme.navySurface.opacity(0.85))
                    .listRowSeparatorTint(DeckTheme.cream.opacity(0.08))
                }

                Section {
                    if player.upNextTracks.isEmpty {
                        Text("Deck complete! Next track deals a brand-new cycle.")
                            .font(.subheadline)
                            .foregroundStyle(DeckTheme.creamMuted)
                    } else {
                        ForEach(Array(player.upNextTracks.enumerated()), id: \.element.id) { index, track in
                            Button {
                                player.jumpToQueueTrack(track)
                            } label: {
                                queueRow(track, badge: "#\(index + 1)", isCurrent: false)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                trackMetadataMenuItems(for: track, includeDelete: false)
                            }
                        }
                    }
                } header: {
                    Text("Up Next (\(player.upNextTracks.count))")
                        .foregroundStyle(DeckTheme.creamMuted)
                }
                .listRowBackground(DeckTheme.navySurface.opacity(0.45))
                .listRowSeparatorTint(DeckTheme.cream.opacity(0.08))

                if !player.playedTracks.isEmpty {
                    Section {
                        ForEach(player.playedTracks) { track in
                            Button {
                                player.jumpToQueueTrack(track)
                            } label: {
                                queueRow(track, badge: "DONE", isCurrent: false)
                                    .opacity(0.55)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                trackMetadataMenuItems(for: track, includeDelete: false)
                            }
                        }
                    } header: {
                        Text("Already Played (\(player.playedTracks.count))")
                            .foregroundStyle(DeckTheme.creamMuted)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(DeckTheme.cream.opacity(0.08))
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(DeckTheme.navyBg.ignoresSafeArea())
            .navigationTitle("Deck Queue")
            .safeAreaInset(edge: .bottom) {
                MiniPlayerBar {
                    selectedTab = 0
                }
            }
        }
    }

    private func queueRow(_ track: Track, badge: String, isCurrent: Bool) -> some View {
        HStack(spacing: 10) {
            Text(badge)
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(isCurrent ? DeckTheme.crimsonSoft : DeckTheme.creamMuted)
                .frame(width: 34, alignment: .leading)

            TrackArtworkView(
                image: player.artworkMap[track.id],
                cornerRadius: 8
            )
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? DeckTheme.crimsonSoft : DeckTheme.cream)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(DeckTheme.creamMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isCurrent {
                EqualizerBarsView(isPlaying: player.isPlaying)
            } else if let dur = player.durationMap[track.id], dur > 0 {
                Text(formatTrackTime(dur))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DeckTheme.creamMuted)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// MARK: - Track Title / Artist Editor Sheet

private struct TrackMetadataEditSheet: View {
    @EnvironmentObject private var player: AudioPlayerManager
    @Environment(\.dismiss) private var dismiss

    let track: Track
    @State private var titleText: String
    @State private var artistText: String
    @State private var refetchCover = true

    init(track: Track) {
        self.track = track
        _titleText = State(initialValue: track.title)
        _artistText = State(initialValue: track.artist)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(track.id)
                        .font(.caption)
                        .foregroundStyle(DeckTheme.creamMuted)
                } header: {
                    Text("File")
                }

                Section {
                    TextField("Title", text: $titleText)
                        .textInputAutocapitalization(.words)
                    TextField("Artist", text: $artistText)
                        .textInputAutocapitalization(.words)

                    Button {
                        let previousTitle = titleText
                        titleText = artistText
                        artistText = previousTitle
                    } label: {
                        Label("Swap Title ↔ Artist", systemImage: "arrow.left.arrow.right")
                            .foregroundStyle(DeckTheme.crimsonSoft)
                    }
                } header: {
                    Text("Track Metadata")
                }

                Section {
                    Toggle("Refetch album cover", isOn: $refetchCover)
                        .tint(DeckTheme.crimson)
                } footer: {
                    Text("Turn this on if the current cover is wrong because Title and Artist were reversed.")
                }

                Section {
                    Button {
                        player.updateTrackMetadata(
                            for: track,
                            title: titleText,
                            artist: artistText,
                            refetchCover: refetchCover
                        )
                        dismiss()
                    } label: {
                        HStack {
                            Spacer()
                            Text("Save Changes")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                        .foregroundStyle(DeckTheme.cream)
                    }
                    .listRowBackground(DeckTheme.crimson)
                    .disabled(titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if player.hasMetadataOverride(for: track.id) {
                    Section {
                        Button(role: .destructive) {
                            player.resetTrackMetadataOverride(for: track)
                            dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Text("Reset to Automatic Tags")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(DeckTheme.navyBg.ignoresSafeArea())
            .navigationTitle("Edit Track Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Direct Audio URL Downloader

private struct AudioURLImportSheet: View {
    @EnvironmentObject private var player: AudioPlayerManager
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var isDownloading = false
    @State private var errorMessage: String?

    private let mimeToExtension: [String: String] = [
        "audio/mpeg": "mp3",
        "audio/mp3": "mp3",
        "audio/mp4": "m4a",
        "audio/x-m4a": "m4a",
        "audio/aac": "aac",
        "audio/flac": "flac",
        "audio/x-flac": "flac",
        "audio/wav": "wav",
        "audio/x-wav": "wav",
        "audio/ogg": "ogg",
        "audio/opus": "opus",
        "audio/webm": "webm",
        "audio/x-ms-wma": "wma"
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://example.com/track.mp3", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text("Direct Audio File URL")
                } footer: {
                    Text("Paste a direct link to an audio file you own or have permission to download (.mp3, .m4a, .flac, .wav, .ogg, .opus, etc.). YouTube page links can't be downloaded—use the YouTube tab to stream them online.")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(DeckTheme.crimsonSoft)
                    }
                }

                Section {
                    Button {
                        Task { await downloadAudio() }
                    } label: {
                        HStack {
                            Spacer()
                            if isDownloading {
                                ProgressView()
                                    .tint(DeckTheme.cream)
                                    .padding(.trailing, 6)
                                Text("Downloading...")
                            } else {
                                Text("Download to Offline Library")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                        .foregroundStyle(DeckTheme.cream)
                    }
                    .listRowBackground(DeckTheme.crimson)
                    .disabled(isDownloading || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DeckTheme.navyBg.ignoresSafeArea())
            .navigationTitle("Download Audio URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isDownloading)
                }
            }
        }
    }

    private func downloadAudio() async {
        errorMessage = nil
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else {
            errorMessage = "Enter a valid http:// or https:// audio file URL."
            return
        }

        if host.contains("youtube.com") || host.contains("youtu.be") {
            errorMessage = "YouTube links cannot be downloaded into offline files. Open them in the YouTube tab to stream online."
            return
        }

        isDownloading = true
        defer { isDownloading = false }

        do {
            let (tempURL, response) = try await URLSession.shared.download(from: url)

            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                errorMessage = "Download failed (HTTP \(http.statusCode))."
                return
            }

            let mime = response.mimeType?.lowercased() ?? ""
            if mime.hasPrefix("text/html") || mime.hasPrefix("text/plain") || mime.contains("json") || mime.contains("xml") {
                errorMessage = "This link returned a web page, not an audio file."
                return
            }

            let suggested = response.suggestedFilename ?? url.lastPathComponent
            var fileName = suggested.isEmpty ? "downloaded_track" : suggested
            var ext = (fileName as NSString).pathExtension.lowercased()

            if ext.isEmpty || !Track.supportedExtensions.contains(ext) {
                if let mappedExt = mimeToExtension[mime] {
                    let base = (fileName as NSString).deletingPathExtension
                    fileName = "\(base.isEmpty ? "downloaded_track" : base).\(mappedExt)"
                    ext = mappedExt
                } else {
                    errorMessage = "Unsupported file type. Paste a direct audio link (.mp3, .m4a, .flac, .wav, .ogg, .opus)."
                    return
                }
            }

            let destURL = uniqueDestinationURL(for: fileName, in: Track.musicDirectoryURL)
            try FileManager.default.moveItem(at: tempURL, to: destURL)
            let savedName = destURL.lastPathComponent

            await MainActor.run {
                player.scanLibrary()
                player.statusMessage = "Downloaded \"\(savedName)\" to your offline library."
                dismiss()
            }
        } catch {
            errorMessage = "Download failed: \(error.localizedDescription)"
        }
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
}
