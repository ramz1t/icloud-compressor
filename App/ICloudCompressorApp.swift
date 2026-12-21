import AVKit
import Combine
import Photos
import SwiftUI

@main
struct ICloudCompressorApp: App {
    var body: some Scene {
        WindowGroup("icloud-compressor") {
            LibraryView()
                .frame(minWidth: 620, minHeight: 360)
        }
        .defaultSize(width: 880, height: 480)
    }
}

private struct LibraryView: View {
    @State private var retryDeletion = false
    @State private var access: PHAuthorizationStatus = .notDetermined
    @State private var videos: [LibraryVideo] = []
    @State private var sortOrder = [KeyPathComparator(\LibraryVideo.creationDate, order: .reverse)]
    @State private var isLoading = true
    @State private var selectedVideoIDs: Set<LibraryVideo.ID> = []
    @State private var previewRowID: LibraryVideo.ID?
    @State private var compressionSelection: [LibraryVideo] = []
    @State private var compressionSettings = CompressionSettings()
    @State private var compressionPlan: CompressionPlan?
    @State private var previewVideo: LibraryVideo?

    private var selectedVideo: LibraryVideo? {
        if let previewRowID {
            return videos.first { $0.id == previewRowID }
        }
        guard selectedVideoIDs.count == 1, let id = selectedVideoIDs.first else { return nil }
        return videos.first { $0.id == id }
    }

    var body: some View {
        Group {
            if let compressionPlan {
                CompressionReviewView(plan: compressionPlan, onLibraryChanged: {
                    self.compressionPlan = nil
                    compressionSelection = []
                    selectedVideoIDs.removeAll()
                    Task { await loadVideos() }
                }, onBack: { self.compressionPlan = nil })
            } else if !compressionSelection.isEmpty {
                CompressionSettingsView(
                    videoCount: compressionSelection.count,
                    settings: $compressionSettings,
                    onBack: { compressionSelection = [] },
                    onConfirm: {
                        compressionPlan = CompressionPlan(videos: compressionSelection, settings: compressionSettings)
                    }
                )
            } else if isLoading {
                ProgressView("Loading videos…")
            } else if access == .authorized {
                if videos.isEmpty {
                    ContentUnavailableView("No Videos", systemImage: "video")
                } else {
                    videoTable
                }
            } else if access == .notDetermined {
                ContentUnavailableView {
                    Label("Connect to Photos", systemImage: "photo.on.rectangle")
                } description: {
                    Text("Allow Photos access to list videos in your library.")
                } actions: {
                    Button("Allow Photos Access") {
                        Task { await loadVideos(requestAccess: true) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView(
                    "Photos Access Unavailable",
                    systemImage: "lock",
                    description: Text("Allow full Photos access in System Settings → Privacy & Security → Photos, then refresh.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            if compressionSelection.isEmpty {
                Button {
                    previewVideo = selectedVideo
                } label: {
                    Label("Preview", systemImage: "play.rectangle")
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(isLoading || selectedVideo == nil)

                Button {
                    Task { await loadVideos() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
        .sheet(isPresented: $retryDeletion) {
            RetryDeletionView {
                selectedVideoIDs.removeAll()
                Task { await loadVideos() }
            }
        }
        .sheet(item: $previewVideo) { video in
            VideoPreview(video: video)
        }
        .onChange(of: sortOrder) { _, order in
            videos.sort(using: order)
        }
        .task { await loadVideos() }
    }

    private var videoTable: some View {
        VStack(spacing: 0) {
            Table(videos, selection: $previewRowID, sortOrder: $sortOrder) {
                TableColumn("") { video in
                    Toggle(
                        "Select \(video.filename)",
                        isOn: Binding(
                            get: { selectedVideoIDs.contains(video.id) },
                            set: { isSelected in
                                if isSelected {
                                    selectedVideoIDs.insert(video.id)
                                } else {
                                    selectedVideoIDs.remove(video.id)
                                }
                            }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                }
                .width(32)
                TableColumn("Filename", value: \.filename)
                TableColumn("Capture Date", sortUsing: KeyPathComparator(\LibraryVideo.creationDate)) { video in
                    if let date = video.creationDate {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                    } else {
                        Text("Unknown")
                            .foregroundStyle(.secondary)
                    }
                }
                .width(min: 155, ideal: 190)
                TableColumn("Resolution", sortUsing: KeyPathComparator(\LibraryVideo.pixelCount)) { video in
                    if let resolution = video.resolutionLabel, let dimensions = video.pixelDimensions {
                        Text(resolution)
                            .help(dimensions)
                    } else {
                        Text("Unknown")
                            .foregroundStyle(.secondary)
                    }
                }
                .width(min: 100, ideal: 120)
                TableColumn("File Size", sortUsing: KeyPathComparator(\LibraryVideo.fileSizeBytes)) { video in
                    if let bytes = video.fileSizeBytes {
                        Text(Int64(bytes), format: .byteCount(style: .file))
                    } else {
                        Text("Unknown")
                            .foregroundStyle(.secondary)
                    }
                }
                .width(min: 85, ideal: 100)
                TableColumn("Duration", value: \.duration) { video in
                    Text("\(video.duration, format: .number.precision(.fractionLength(1))) s")
                }
                .width(90)
            }

            Divider()
            HStack {
                Button("Select All") {
                    selectedVideoIDs = Set(videos.map(\.id))
                }
                .disabled(selectedVideoIDs.count == videos.count)

                Text("\(selectedVideoIDs.count) of \(videos.count) selected")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Spacer()

                Button("Retry Deletion…") { retryDeletion = true }
                    .help("Review originals from a previous export folder")
                Button("Continue") {
                    compressionSelection = videos.filter { selectedVideoIDs.contains($0.id) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedVideoIDs.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func loadVideos(requestAccess: Bool = false) async {
        isLoading = true
        defer { isLoading = false }

        access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if requestAccess && access == .notDetermined {
            access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }

        guard access == .authorized else {
            videos = []
            selectedVideoIDs.removeAll()
            previewRowID = nil
            return
        }

        let fetchedVideos = await Task.detached(priority: .userInitiated) {
            VideoLibrary.fetchVideos()
        }.value
        videos = fetchedVideos.sorted(using: sortOrder)
        let visibleVideoIDs = Set(videos.map(\.id))
        selectedVideoIDs.formIntersection(visibleVideoIDs)
        if let previewRowID, !visibleVideoIDs.contains(previewRowID) {
            self.previewRowID = nil
        }
    }
}

private struct VideoPreview: View {
    let video: LibraryVideo

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var requestID: PHImageRequestID?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(video.filename)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)

            Divider()
            Group {
                if let player, let item = player.currentItem {
                    VideoPlayer(player: player)
                        .onReceive(item.publisher(for: \.status).receive(on: RunLoop.main)) { status in
                            guard status == .failed else { return }
                            player.pause()
                            errorMessage = item.error?.localizedDescription ?? "The video could not be played."
                            self.player = nil
                        }
                } else if let errorMessage {
                    ContentUnavailableView(
                        "Video Unavailable",
                        systemImage: "exclamationmark.triangle",
                        description: Text(errorMessage)
                    )
                } else {
                    ProgressView("Loading video…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, idealWidth: 720, minHeight: 360, idealHeight: 480)
        .onAppear(perform: loadVideo)
        .onDisappear {
            if let requestID {
                PHImageManager.default().cancelImageRequest(requestID)
                self.requestID = nil
            }
            player?.pause()
        }
    }

    private func loadVideo() {
        let fetchOptions = PHFetchOptions()
        fetchOptions.includeHiddenAssets = true
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [video.id], options: fetchOptions)
        guard let asset = assets.firstObject else {
            errorMessage = "The video is no longer accessible in Photos."
            return
        }

        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true

        requestID = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, info in
            let error = info?[PHImageErrorKey] as? NSError
            Task { @MainActor in
                guard requestID != nil else { return }
                requestID = nil

                if let item {
                    let previewPlayer = AVPlayer(playerItem: item)
                    player = previewPlayer
                    previewPlayer.play()
                } else {
                    errorMessage = error?.localizedDescription ?? "Photos couldn’t load the video for playback."
                }
            }
        }
    }
}
