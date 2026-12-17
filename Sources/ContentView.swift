import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var player: AudioPlayerManager
    @State private var showImporter = false
    @State private var searchText = ""
    @State private var sliderValue: Double = 0

    var filteredTracks: [Track] {
        if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return player.tracks
        }
        let q = searchText.lowercased()
        return player.tracks.filter {
            $0.title.lowercased().contains(q) ||
            $0.artist.lowercased().contains(q) ||
            $0.fileExtension.lowercased().contains(q)
        }
    }

    var body: some View {
        TabView {
            playerTab
                .tabItem {
                    Label("Player", systemImage: "play.circle.fill")
                }

            libraryTab
                .tabItem {
                    Label("Library", systemImage: "music.note.list")
                }

            queueTab
                .tabItem {
                    Label("Deck Queue", systemImage: "shuffle")
                }
        }
        .tint(.indigo)
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                player.importFiles(from: urls)
            }
        }
        .alert("Notice", isPresented: Binding(
            get: { player.statusMessage != nil },
            set: { if !$0 { player.statusMessage = nil } }
        )) {
            Button("OK", role: .cancel) { player.statusMessage = nil }
        } message: {
            Text(player.statusMessage ?? "")
        }
    }

    // MARK: - Player Tab

    private var playerTab: some View {
        NavigationStack {
            VStack(spacing: 22) {
                if let track = player.currentTrack {
                    artworkView(for: track)

                    VStack(spacing: 6) {
                        Text(track.title)
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                            .lineLimit(2)

                        HStack(spacing: 8) {
                            Text(track.artist)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text(track.fileExtension)
                                .font(.caption2.bold())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.indigo.opacity(0.18))
                                .foregroundStyle(.indigo)
                                .clipShape(Capsule())
                        }

                        Text("Card \(player.currentIndex + 1) of \(player.shuffleQueue.count) in this cycle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)

                    VStack(spacing: 4) {
                        Slider(
                            value: Binding(
                                get: { player.isSeeking ? sliderValue : player.currentTime },
                                set: { newVal in
                                    sliderValue = newVal
                                    player.isSeeking = true
                                }
                            ),
                            in: 0...max(player.duration, 1),
                            onEditingChanged: { editing in
                                if !editing {
                                    player.seek(to: sliderValue)
                                    player.isSeeking = false
                                }
                            }
                        )
                        HStack {
                            Text(formatTime(player.isSeeking ? sliderValue : player.currentTime))
                            Spacer()
                            Text(formatTime(player.duration))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 24)

                    HStack(spacing: 42) {
                        Button { player.previousTrack() } label: {
                            Image(systemName: "backward.fill")
                                .font(.title)
                        }

                        Button { player.togglePlayPause() } label: {
                            Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 68))
                        }

                        Button { player.nextTrack() } label: {
                            Image(systemName: "forward.fill")
                                .font(.title)
                        }
                    }
                    .foregroundStyle(.primary)

                    Button {
                        player.dealNewShuffleAndPlay()
                    } label: {
                        Label("New Full Shuffle Deck", systemImage: "shuffle")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.horizontal, 24)
                } else {
                    ContentUnavailableView(
                        "No Audio Files Yet",
                        systemImage: "waveform.circle",
                        description: Text("Import any MP3, FLAC, M4A, WAV, OGG, Opus, WMA, or video-audio files from your iPhone.")
                    )
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import Audio Files", systemImage: "plus.circle.fill")
                            .font(.headline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.vertical)
            .navigationTitle("DeckPlay")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }

    private func artworkView(for track: Track) -> some View {
        Group {
            if let img = player.artworkMap[track.id] {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [.indigo.opacity(0.85), .purple.opacity(0.75)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "music.note")
                        .font(.system(size: 72, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .frame(width: 240, height: 240)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(radius: 10, y: 6)
    }

    // MARK: - Library Tab

    private var libraryTab: some View {
        NavigationStack {
            List {
                if filteredTracks.isEmpty {
                    ContentUnavailableView(
                        "Library Empty",
                        systemImage: "folder.badge.plus",
                        description: Text("Tap + to import files, or copy them into On My iPhone → DeckPlay → Music and tap Rescan.")
                    )
                } else {
                    ForEach(filteredTracks) { track in
                        Button {
                            player.playTrackFromLibrary(track)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: player.currentTrack?.id == track.id ? "speaker.wave.2.fill" : "music.note")
                                    .foregroundStyle(player.currentTrack?.id == track.id ? .indigo : .secondary)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.title)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(track.artist)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(track.fileExtension)
                                    .font(.caption2.bold())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        let toDelete = offsets.map { filteredTracks[$0] }
                        toDelete.forEach { player.deleteTrack($0) }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search title, artist, format")
            .navigationTitle("Library (\(player.tracks.count))")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        player.scanLibrary()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }

    // MARK: - Queue Tab

    private var queueTab: some View {
        NavigationStack {
            List {
                if let current = player.currentTrack {
                    Section("Now Playing") {
                        queueRow(current, badge: "NOW")
                    }
                }

                Section("Up Next — Unplayed in This Cycle (\(player.upNextTracks.count))") {
                    if player.upNextTracks.isEmpty {
                        Text("Deck complete! Next track deals a brand-new cycle.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(player.upNextTracks.enumerated()), id: \.element.id) { index, track in
                            Button {
                                player.jumpToQueueTrack(track)
                            } label: {
                                queueRow(track, badge: "#\(index + 1)")
                            }
                        }
                    }
                }

                if !player.playedTracks.isEmpty {
                    Section("Already Played This Cycle (\(player.playedTracks.count))") {
                        ForEach(player.playedTracks) { track in
                            Button {
                                player.jumpToQueueTrack(track)
                            } label: {
                                queueRow(track, badge: "DONE")
                                    .opacity(0.6)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Deck Queue")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            player.dealNewShuffleAndPlay()
                        } label: {
                            Label("New Full Deck (Restart Cycle)", systemImage: "shuffle")
                        }
                        Button {
                            player.reshuffleRemaining()
                        } label: {
                            Label("Reshuffle Remaining Only", systemImage: "shuffle.circle")
                        }
                    } label: {
                        Image(systemName: "shuffle")
                    }
                }
            }
        }
    }

    private func queueRow(_ track: Track, badge: String) -> some View {
        HStack {
            Text(badge)
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(.indigo)
                .frame(width: 38, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(track.artist) • \(track.fileExtension)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
