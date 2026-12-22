import AVKit
import Combine
import Photos
import SwiftUI

@main
struct ICloudCompressorApp: App {
    var body: some Scene {
        WindowGroup("icloud-compressor") {
            LibraryView()
                .frame(minWidth: 620, minHeight: 440)
        }
        .defaultSize(width: 880, height: 550)
    }
}

private struct LibraryView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var movingBack = false
    @State private var showAbout = false
    @State private var summary: ExportSummary?
    @State private var access: PHAuthorizationStatus = .notDetermined
    @State private var thumbnails: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        return cache
    }()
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
        ZStack {
            if let summary {
                SuccessView(summary: summary, startAgain: startAgain)
                    .transition(.push(from: movingBack ? .leading : .trailing))
            } else if let compressionPlan {
                CompressionReviewView(plan: compressionPlan, onBack: {
                    navigate(back: true) { self.compressionPlan = nil }
                }) { outcome in
                    navigate { summary = outcome }
                }
                .transition(.push(from: movingBack ? .leading : .trailing))
            } else if !compressionSelection.isEmpty {
                CompressionSettingsView(videoCount: compressionSelection.count, settings: $compressionSettings, onBack: {
                    navigate(back: true) { compressionSelection = [] }
                }) {
                    navigate {
                        compressionPlan = CompressionPlan(videos: compressionSelection, settings: compressionSettings)
                    }
                }
                .transition(.push(from: movingBack ? .leading : .trailing))
            } else {
                library
                    .transition(.push(from: movingBack ? .leading : .trailing))
            }
        }
        .clipped()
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

            Button {
                showAbout = true
            } label: {
                Label("About icloud-compressor", systemImage: "info.circle")
            }
            .labelStyle(.iconOnly)
        }
        .sheet(isPresented: $showAbout) {
            AboutView()
        }
        .sheet(item: $previewVideo) { video in
            VideoPreview(video: video)
        }
        .onChange(of: sortOrder) { _, order in
            videos.sort(using: order)
        }
        .task { await loadVideos() }
    }

    private func navigate(back: Bool = false, _ change: () -> Void) {
        movingBack = back
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.32), change)
    }

    private func startAgain() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            movingBack = false
            summary = nil
            compressionPlan = nil
            compressionSelection = []
            compressionSettings = CompressionSettings()
            selectedVideoIDs.removeAll()
            previewRowID = nil
            isLoading = true
        }
        Task { await loadVideos() }
    }

    private var library: some View {
        VStack(spacing: 0) {
            StepHeader(number: 1, title: "Select videos")
            if isLoading {
                ProgressView("Loading videos…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Photos Access Unavailable",
                    systemImage: "lock",
                    description: Text("Allow full Photos access in System Settings → Privacy & Security → Photos, then refresh.")
                )
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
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
                TableColumn("Filename", value: \.filename) { video in
                    HStack(spacing: 8) {
                        VideoThumbnail(id: video.id, cache: thumbnails)
                            .frame(width: 56, height: 32)
                            .background {
                                Image(systemName: "video")
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(.quaternary)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .accessibilityHidden(true)
                        Text(video.filename).lineLimit(1).truncationMode(.middle)
                    }
                    .padding(.vertical, 3)
                }
                .width(min: 170, ideal: 235)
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
                Button(selectedVideoIDs.count == videos.count ? "Clear selection" : "Select all") {
                    selectedVideoIDs = selectedVideoIDs.count == videos.count ? [] : Set(videos.map(\.id))
                }

                Text("\(selectedVideoIDs.count) of \(videos.count) selected · \(videos.sizeSummary(selected: selectedVideoIDs))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Spacer()

                Button("Continue") {
                    navigate { compressionSelection = videos.filter { selectedVideoIDs.contains($0.id) } }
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
        thumbnails.removeAllObjects()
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

private struct VideoThumbnail: NSViewRepresentable {
    let id: String
    let cache: NSCache<NSString, NSImage>

    func makeNSView(context: Context) -> ThumbnailView { ThumbnailView() }

    func updateNSView(_ view: ThumbnailView, context: Context) {
        view.configure(id: id, cache: cache)
    }

    static func dismantleNSView(_ view: ThumbnailView, coordinator: ()) {
        view.reset()
    }
}

// A table can prepare cells outside the viewport. Check the actual clipped
// bounds before requesting an image, including when a prepared row scrolls in.
private final class ThumbnailView: NSView {
    private var assetID: String?
    private var cache: NSCache<NSString, NSImage>?
    private var request: PHImageRequestID?
    private var pending: Task<Void, Never>?
    private var generation = UUID()
    private var loaded = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(id: String, cache: NSCache<NSString, NSImage>) {
        if id != assetID {
            reset()
            assetID = id
            self.cache = cache
        }
        updateVisibility()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        if window != nil, let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(updateVisibility),
                                                   name: NSView.boundsDidChangeNotification, object: clip)
        }
        updateVisibility()
    }

    override func layout() {
        super.layout()
        updateVisibility()
    }

    func reset() {
        cancel()
        assetID = nil
        loaded = false
        layer?.contents = nil
    }

    private func cancel() {
        generation = UUID()
        pending?.cancel()
        pending = nil
        if let request {
            PHImageManager.default().cancelImageRequest(request)
            self.request = nil
        }
    }

    private var isOnscreen: Bool {
        window != nil && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
    }

    @objc private func updateVisibility() {
        guard let id = assetID else { return }
        guard isOnscreen else {
            if pending != nil || request != nil { cancel() }
            return
        }
        guard !loaded, pending == nil, request == nil else { return }
        if let image = cache?.object(forKey: id as NSString) {
            displayImage(image)
            return
        }
        let token = generation
        pending = Task { [weak self] in
            // Skip rows that pass through during a fast scroll.
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            guard self?.isOnscreen == true else {
                self?.pending = nil
                return
            }
            let asset = await Task.detached(priority: .userInitiated) {
                let fetch = PHFetchOptions()
                fetch.includeHiddenAssets = true
                return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: fetch).firstObject
            }.value
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.pending = nil
            guard self.isOnscreen, let asset else { return }
            self.requestThumbnail(asset, token: token)
        }
    }

    private func requestThumbnail(_ asset: PHAsset, token: UUID) {
        let id = asset.localIdentifier
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.resizeMode = .fast
        options.deliveryMode = .opportunistic
        request = PHImageManager.default().requestImage(
            for: asset, targetSize: CGSize(width: 112, height: 64), contentMode: .aspectFill, options: options
        ) { @Sendable [weak self] image, info in
            let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
            Task { @MainActor in
                guard let self, self.generation == token, self.request != nil else { return }
                if !degraded { self.request = nil }
                guard let image else { return }
                self.displayImage(image)
                if !degraded { self.cache?.setObject(image, forKey: id as NSString) }
            }
        }
    }

    private func displayImage(_ image: NSImage) {
        loaded = true
        wantsLayer = true
        layer?.contentsGravity = .resizeAspectFill
        layer?.masksToBounds = true
        layer?.contents = image
    }
}

private struct AboutView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text("icloud-compressor").font(.title.bold())
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text("Version \(version)").foregroundStyle(.secondary)
                }
            }
            Text("This app uses [FFmpeg](https://ffmpeg.org/) to compress videos from Apple Photos on your Mac. Save the copies to a folder or add them back to Photos.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Text("Made by Ramz1").foregroundStyle(.secondary)
                Divider().frame(height: 14)
                Link("GitHub", destination: URL(string: "https://github.com/ramz1t/icloud-compressor")!)
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .padding(28)
        .frame(width: 400)
    }
}

private struct VideoPreview: View {
    let video: LibraryVideo

    @Environment(\.dismiss) private var dismiss
    @StateObject private var playback = PreviewPlayback()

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
                if let player = playback.player {
                    PreviewPlayerView(player: player)
                } else if let errorMessage = playback.errorMessage {
                    ContentUnavailableView {
                        Label("Video Unavailable", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Try Again") { playback.load(video.id) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    ProgressView("Loading video…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, idealWidth: 720, minHeight: 440, idealHeight: 480)
        .onAppear { playback.load(video.id) }
        .onDisappear { playback.stop() }
    }
}

// Avoid SwiftUI VideoPlayer's _AVKit_SwiftUI metadata initialization on macOS.
private struct PreviewPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}

@MainActor
final class PreviewPlayback: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var errorMessage: String?
    private var requestID: PHImageRequestID?
    private var generation = UUID()
    private var observations = Set<AnyCancellable>()

    func load(_ id: String, retry: Bool = false) {
        stop()
        errorMessage = nil
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject,
              asset.mediaType == .video else {
            errorMessage = "The video is no longer accessible in Photos."
            return
        }

        let request = PHVideoRequestOptions()
        request.isNetworkAccessAllowed = true
        request.version = .current
        request.deliveryMode = .fastFormat
        let token = generation
        requestID = PHImageManager.default().requestAVAsset(forVideo: asset, options: request) {
            @Sendable [weak self] avAsset, mix, info in
            let cancelled = info?[PHImageCancelledKey] as? Bool == true
            let error = info?[PHImageErrorKey] as? NSError
            Task { @MainActor in
                guard let self, self.generation == token, self.requestID != nil else { return }
                self.requestID = nil
                guard !cancelled else {
                    self.errorMessage = "Photos cancelled the preview request."
                    return
                }
                guard let avAsset else {
                    if !retry, Self.isNetworkError(error) {
                        try? await Task.sleep(for: .seconds(1))
                        guard self.generation == token, !Task.isCancelled else { return }
                        self.load(id, retry: true)
                    } else {
                        self.fail(error)
                    }
                    return
                }
                self.play(avAsset, audioMix: mix)
            }
        }
    }

    private func play(_ asset: AVAsset, audioMix: AVAudioMix?) {
        // Every preview owns a fresh item, even if Photos caches the asset.
        let item = AVPlayerItem(asset: asset)
        item.audioMix = audioMix
        let token = generation
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, self.generation == token else { return }
                if status == .failed {
                    self.fail(self.player?.currentItem?.error)
                } else if status == .readyToPlay {
                    self.player?.play()
                }
            }
            .store(in: &observations)
        NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, self.generation == token else { return }
                self.fail(notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)
            }
            .store(in: &observations)
        player = AVPlayer(playerItem: item)
    }

    private static func isNetworkError(_ error: NSError?) -> Bool {
        guard let error else { return false }
        return error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.Code.networkError.rawValue
    }

    private func fail(_ error: Error?) {
        stop()
        if Self.isNetworkError(error as NSError?) {
            errorMessage = "Photos couldn’t download this video from iCloud. Check your connection or open the video in Photos and let it load, then try again."
        } else {
            errorMessage = error?.localizedDescription ?? "The video could not be played."
        }
    }

    func stop() {
        // Invalidate queued callbacks before cancelling the request or detaching the item.
        generation = UUID()
        if let requestID {
            self.requestID = nil
            PHImageManager.default().cancelImageRequest(requestID)
        }
        observations.removeAll()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}
