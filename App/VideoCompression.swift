import AVFoundation
import CryptoKit
import Foundation
import Photos

enum OutputResolution: Int, CaseIterable, Identifiable, Sendable {
    case hd = 720
    case fullHD = 1080
    case qhd = 1440
    case uhd = 2160

    var id: Int { rawValue }
    var longEdge: Int { rawValue * 16 / 9 }
    var title: String { self == .uhd ? "4K (2160p)" : "\(rawValue)p" }

    var videoBitsPerSecond: Int {
        switch self {
        case .hd: 2_500_000
        case .fullHD: 5_000_000
        case .qhd: 9_000_000
        case .uhd: 18_000_000
        }
    }
}

struct CompressionSettings: Sendable {
    var resolution: OutputResolution = .fullHD
    var frameRate: Int?
    var hardwareEncoding = true

    private let estimatedAudioBitsPerSecond = 256_000

    func videoBitRate(for video: LibraryVideo) -> Int {
        let frameRateFactor = max(1, Double(frameRate ?? 30) / 30)
        let target = Double(resolution.videoBitsPerSecond) * frameRateFactor
        guard let bytes = video.fileSizeBytes, video.duration > 0 else { return Int(target) }

        let sourceRate = Double(bytes) * 8 / video.duration
        let reducedRate = sourceRate * 0.75 - Double(estimatedAudioBitsPerSecond)
        return Int(min(target, max(200_000, reducedRate)))
    }

    func estimatedByteCount(for video: LibraryVideo) -> Int64? {
        let bytes = video.duration * Double(videoBitRate(for: video) + estimatedAudioBitsPerSecond) / 8
        guard bytes.isFinite, bytes > 0, bytes < Double(Int64.max) else { return nil }
        return Int64(bytes.rounded())
    }

    func ffmpegArguments(for video: LibraryVideo, input: URL, output: URL, threads: Int) throws -> [String] {
        let container: String
        switch output.pathExtension.lowercased() {
        case "mov": container = "mov"
        case "mp4", "m4v": container = "mp4"
        default: throw CompressionFailure.unsupportedExtension(output.pathExtension)
        }

        let short = resolution.rawValue
        let long = resolution.longEdge
        let scale = "scale=w='min(iw,if(gte(iw,ih),\(long),\(short)))':"
            + "h='min(ih,if(gte(iw,ih),\(short),\(long)))':"
            + "force_original_aspect_ratio=decrease:force_divisible_by=2"
        let filter = frameRate.map { "\(scale),fps=\($0)" } ?? scale
        let threadCount = String(threads)
        let encoder = hardwareEncoding
            ? ["-c:V:0", "hevc_videotoolbox", "-allow_sw:V:0", "0"]
            : ["-c:V:0", "libx265", "-threads:V:0", threadCount,
               "-x265-params", "pools=\(threads):log-level=error", "-preset", "medium"]
        return [
            "-nostdin", "-hide_banner", "-loglevel", "level+info", "-n",
            "-threads", threadCount, "-filter_threads", threadCount, "-i", input.path,
            "-map", "0", "-map_metadata", "0", "-map_chapters", "0", "-c", "copy",
            "-filter:V:0", filter, "-fps_mode:V:0", "passthrough",
        ] + encoder + [
            "-b:V:0", String(videoBitRate(for: video)),
            "-tag:V:0", "hvc1", "-movflags", "+use_metadata_tags", "-f", container, output.path,
        ]
    }
}

struct CompressionPlan: Sendable {
    let videos: [LibraryVideo]
    let settings: CompressionSettings

    static var ffmpegExecutable: URL? {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "ffmpeg"),
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return executable
    }

    static var ffmpegMissingMessage: String {
        "This app build has no bundled FFmpeg. Use a packaged build or rebuild with a standalone FFmpeg executable in build/tools/ffmpeg."
    }

    func exportCopies(
        to folder: URL,
        importIntoPhotos: Bool,
        progress: @escaping @Sendable (CompressionProgress) async -> Void
    ) async throws -> CompressionResult {
        let fm = FileManager.default
        guard let ffmpeg = Self.ffmpegExecutable else {
            throw CompressionFailure.ffmpegMissing
        }

        let hasAccess = folder.startAccessingSecurityScopedResource()
        defer { if hasAccess { folder.stopAccessingSecurityScopedResource() } }

        let batch = UUID().uuidString
        let scratch = fm.temporaryDirectory.appendingPathComponent("icloud-compressor-\(batch)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }

        let destination = folder.appendingPathComponent("Compressed Videos \(batch.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let threads = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let fetchOptions = PHFetchOptions()
        fetchOptions.includeHiddenAssets = true
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: videos.map(\.id), options: fetchOptions)
        var assetsByID: [LibraryVideo.ID: PHAsset] = [:]
        assets.enumerateObjects { asset, _, _ in assetsByID[asset.localIdentifier] = asset }
        var failures: [String] = []
        var saved = 0
        var verified: [VerifiedReplacement] = []

        for (index, video) in videos.enumerated() {
            await progress(.init(fileIndex: index, stage: .preparing))
            let originalURL = URL(fileURLWithPath: video.filename)
            let originalExtension = originalURL.pathExtension
            let source = scratch.appendingPathComponent("source-\(index)")
            let input = originalExtension.isEmpty ? source : source.appendingPathExtension(originalExtension)
            let filename = originalURL.deletingPathExtension().lastPathComponent
            let folderName = "\(index + 1)-\(filename)"
            let staged = scratch.appendingPathComponent(folderName, isDirectory: true)
            let output = staged.appendingPathComponent(filename)
                .appendingPathExtension(originalExtension.isEmpty ? "mov" : originalExtension)
            defer {
                try? fm.removeItem(at: input)
                try? fm.removeItem(at: staged)
            }

            do {
                guard let asset = assetsByID[video.id],
                      let original = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video })
                else { throw CompressionFailure.sourceMissing }

                try fm.createDirectory(at: staged, withIntermediateDirectories: false)
                await progress(.init(fileIndex: index, stage: .downloading))
                try await Self.download(original, to: input) { fraction in
                    Task { await progress(.init(fileIndex: index, stage: .downloading, fraction: fraction)) }
                }

                await progress(.init(fileIndex: index, stage: .encoding))
                let camera = try await CameraMetadata.read(from: input)
                let sourceDuration = try? await AVURLAsset(url: input).load(.duration).seconds
                let duration = sourceDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? video.duration
                let sidecars = try await encodeVideo(
                    ffmpeg, video: video, input: input, output: output, threads: threads,
                    metadata: camera.ffmpegArguments, duration: duration,
                    errorLog: scratch.appendingPathComponent("ffmpeg-errors.log")
                ) { stage, fraction in
                    await progress(.init(fileIndex: index, stage: stage, fraction: fraction))
                }

                await progress(.init(fileIndex: index, stage: .saving))
                try await camera.finishExport(at: output)
                let metadata = PhotoLibraryMetadata(asset: asset, filename: video.filename)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(metadata).write(to: staged.appendingPathComponent("photos-metadata.json"))
                try fm.copyItem(at: staged, to: destination.appendingPathComponent(folderName, isDirectory: true))
                saved += 1
                if !sidecars.isEmpty {
                    let files = sidecars.joined(separator: ", ")
                    failures.append("\(video.filename) saved locally. Unsupported data tracks were saved separately as \(files) without timing. Photos import and deletion skipped to protect the original.")
                    continue
                }
                if importIntoPhotos {
                    await progress(.init(fileIndex: index, stage: .importing))
                    let name = "\(filename)-compressed-\(batch.prefix(8))-\(index + 1).\(output.pathExtension)"
                    let replacement = try await VerifiedReplacement.create(
                        original: asset, originalName: video.filename, input: input, output: output, name: name
                    ) {
                        await progress(.init(fileIndex: index, stage: .verifying))
                    }
                    verified.append(replacement)
                }
            } catch {
                failures.append("\(video.filename): \(error.localizedDescription)")
            }
            await progress(.init(fileIndex: index, stage: .finished))
        }

        return CompressionResult(folder: destination, count: saved, failures: failures, verified: verified)
    }

    fileprivate static func download(
        _ resource: PHAssetResource,
        to url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = progress
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func encodeVideo(
        _ ffmpeg: URL, video: LibraryVideo, input: URL, output: URL, threads: Int,
        metadata: [String], duration: Double, errorLog: URL,
        progress: (CompressionProgress.Stage, Double) async -> Void
    ) async throws -> [String] {
        func attempt(_ options: CompressionSettings, stage: CompressionProgress.Stage) async throws -> [String] {
            var args = try options.ffmpegArguments(for: video, input: input, output: output, threads: threads)
            args.insert(contentsOf: metadata, at: args.count - 1)
            if stage == .cpuRetry, let flag = args.firstIndex(of: "-n") {
                // The hardware attempt may have left a partial file in private staging.
                args[flag] = "-y"
            }
            return try await Self.encode(ffmpeg, arguments: args, output: output, duration: duration,
                                         errorLog: errorLog) { await progress(stage, $0) }
        }

        do {
            return try await attempt(settings, stage: .encoding)
        } catch CompressionFailure.ffmpegFailed(let message) where settings.hardwareEncoding &&
            message.contains("hevc_videotoolbox") {
            try Task.checkCancellation()
            var software = settings
            software.hardwareEncoding = false
            await progress(.cpuRetry, 0)
            return try await attempt(software, stage: .cpuRetry)
        }
    }

    // Keep the all-stream export whenever possible. On an MP4 header failure,
    // the initial 1:1 mapping lets us check the rejected index against the input.
    static func encode(
        _ ffmpeg: URL, arguments: [String], output: URL, duration: Double,
        errorLog: URL, progress: (Double) async -> Void
    ) async throws -> [String] {
        do {
            try await run(ffmpeg, arguments: arguments, duration: duration, errorLog: errorLog, progress: progress)
            return []
        } catch CompressionFailure.ffmpegFailed(let message) {
            let failure = CompressionFailure.ffmpegFailed(message)
            guard ["mp4", "m4v"].contains(output.pathExtension.lowercased()),
                  let rejected = message.firstMatch(of: #/Could not find tag for codec none in stream #([0-9]+),/#),
                  let map = arguments.firstIndex(of: "-map"), arguments[map + 1] == "0",
                  let noOverwrite = arguments.firstIndex(where: { $0 == "-n" || $0 == "-y" }) else { throw failure }

            let log = try FileHandle(forReadingFrom: errorLog)
            defer { try? log.close() }
            let header = String(decoding: try log.read(upToCount: 65536) ?? Data(), as: UTF8.self)
                .components(separatedBy: "Stream mapping:")[0]
            let dataStreams = header.split(separator: "\n").compactMap { line in
                line.firstMatch(of: #/^\[info\]   Stream #0:([0-9]+)(?:\[[^\]]+\])?(?:\([^)]*\))?: Data: /#)
                    .map { String($0.1) }
            }
            guard dataStreams.contains(String(rejected.1)), Set(dataStreams).count == dataStreams.count,
                  let inputFlag = arguments.firstIndex(of: "-i") else { throw failure }
            let input = URL(fileURLWithPath: arguments[inputFlag + 1])
            let tracks = dataStreams.compactMap(Int.init)
            guard tracks.count == dataStreams.count else { throw failure }

            var retry = arguments
            // The failed header left a partial file in this export's private staging directory.
            retry[noOverwrite] = "-y"
            retry.insert(contentsOf: tracks.flatMap { ["-map", "-0:\($0)"] }, at: map + 2)
            if let scale = try? CameraMetadata.movieTimescale(input) {
                let options = ["-write_tmcd", "0", "-movie_timescale", String(scale)]
                retry.insert(contentsOf: options, at: retry.count - 1)
            }
            let files = tracks.map { "data-track-\($0).bin" }
            let scratch = errorLog.deletingLastPathComponent()
            let payloads = files.map { _ in scratch.appendingPathComponent(UUID().uuidString) }
            defer { for url in payloads { try? FileManager.default.removeItem(at: url) } }
            for (track, url) in zip(tracks, payloads) {
                retry += ["-map", "0:\(track)", "-c", "copy", "-f", "data", url.path]
            }
            try await run(ffmpeg, arguments: retry, duration: duration, errorLog: errorLog, progress: progress)
            if try CameraMetadata.restoreDataTracks(input: input, output: output, tracks: tracks, payloads: payloads) {
                return []
            }
            for (url, file) in zip(payloads, files) {
                try FileManager.default.moveItem(at: url, to: output.deletingLastPathComponent().appendingPathComponent(file))
            }
            return files
        }
    }

    private static func run(
        _ ffmpeg: URL,
        arguments: [String],
        duration: Double,
        errorLog: URL,
        progress: (Double) async -> Void
    ) async throws {
        try Data().write(to: errorLog)
        let errors = try FileHandle(forUpdating: errorLog)
        defer { try? errors.close() }

        let process = Process()
        let reports = Pipe()
        process.executableURL = ffmpeg
        process.arguments = ["-nostats", "-stats_period", "0.25", "-progress", "pipe:1"] + arguments
        process.standardError = errors
        process.standardOutput = reports
        let (exit, completion) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { finished in
            completion.yield(finished.terminationStatus)
            completion.finish()
        }
        do {
            try process.run()
        } catch {
            throw CompressionFailure.ffmpegLaunch(error.localizedDescription)
        }

        defer {
            if process.isRunning {
                process.terminate()
            }
        }
        for try await line in reports.fileHandleForReading.bytes.lines {
            let prefix = "out_time_us="
            guard duration.isFinite, duration > 0, line.hasPrefix(prefix),
                  let microseconds = Int64(line.dropFirst(prefix.count)) else { continue }
            let fraction = Double(microseconds) / 1_000_000 / duration
            await progress(min(0.99, max(0, fraction)))
        }
        var statuses = exit.makeAsyncIterator()
        guard let status = await statuses.next() else { throw CancellationError() }
        guard status == 0 else {
            let end = try errors.seekToEnd()
            try errors.seek(toOffset: end > 3000 ? end - 3000 : 0)
            let messages = try errors.read(upToCount: 3000) ?? Data()
            let diagnostics = String(decoding: messages, as: UTF8.self).split(separator: "\n")
                .filter { $0.contains("[error]") || $0.contains("[fatal]") || $0.contains("[panic]") }
                .joined(separator: "\n")
            throw CompressionFailure.ffmpegFailed(diagnostics.isEmpty ? "FFmpeg exited with status \(status)." : diagnostics)
        }
    }
}

struct CompressionProgress: Sendable {
    enum Stage: Int, Sendable {
        case preparing, downloading, encoding, cpuRetry, saving, importing, verifying, finished
    }

    let fileIndex: Int
    let stage: Stage
    var fraction: Double? = nil

    func follows(_ previous: Self) -> Bool {
        if fileIndex != previous.fileIndex { return fileIndex > previous.fileIndex }
        if stage != previous.stage { return stage.rawValue > previous.stage.rawValue }
        return (fraction ?? 0) >= (previous.fraction ?? 0)
    }
}

private struct PhotoLibraryMetadata: Codable, Equatable, Sendable {
    let filename: String
    let assetIdentifier: String
    let creationDate: Date?
    var modificationDate: Date?
    let latitude: Double?
    let longitude: Double?
    let altitude: Double?
    let isFavorite: Bool
    let isHidden: Bool

    init(asset: PHAsset, filename: String) {
        self.filename = filename
        assetIdentifier = asset.localIdentifier
        creationDate = asset.creationDate
        modificationDate = asset.modificationDate
        latitude = asset.location?.coordinate.latitude
        longitude = asset.location?.coordinate.longitude
        altitude = asset.location?.altitude
        isFavorite = asset.isFavorite
        isHidden = asset.isHidden
    }
}

struct CompressionResult: Sendable {
    let folder: URL
    let count: Int
    let failures: [String]
    let verified: [VerifiedReplacement]
}

private enum CompressionFailure: LocalizedError {
    case ffmpegMissing
    case ffmpegLaunch(String)
    case ffmpegFailed(String)
    case sourceMissing
    case unsupportedExtension(String)

    var errorDescription: String? {
        switch self {
        case .ffmpegMissing: CompressionPlan.ffmpegMissingMessage
        case .ffmpegLaunch(let message): "FFmpeg could not start. Check that it is built for this Mac. \(message)"
        case .ffmpegFailed(let message): "FFmpeg could not preserve the streams or encode the video. \(message)"
        case .sourceMissing: "The original video is no longer available in Photos."
        case .unsupportedExtension(let ext): "Export does not support .\(ext). Supported extensions are .mov, .mp4, and .m4v."
        }
    }
}

private struct ExportEntry {
    let metadata: PhotoLibraryMetadata
    let copyName: String
    let output: URL

    static func readBatch(_ folder: URL) throws -> [Self] {
        let batch = folder.lastPathComponent.suffix(8)
        let invalid = ReplacementError.stopped("Choose the intact Compressed Videos XXXXXXXX folder from the previous export.")
        guard folder.lastPathComponent == "Compressed Videos \(batch)",
              batch.allSatisfy(\.isHexDigit) else { throw invalid }
        let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                    options: .skipsHiddenFiles)
        guard !children.isEmpty else { throw invalid }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var entries: [Self] = []
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw invalid }
            let contents = try FileManager.default.contentsOfDirectory(atPath: child.path)
            guard !contents.contains(where: { $0.hasPrefix("data-track-") && $0.hasSuffix(".bin") }) else {
                throw ReplacementError.stopped("This export contains separate data tracks. Keep the original in Photos.")
            }
            let index = child.lastPathComponent.prefix(while: \.isNumber)
            let json = child.appendingPathComponent("photos-metadata.json")
            guard let n = Int(index), n > 0, String(n) == index,
                  try json.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  let saved = try? decoder.decode(PhotoLibraryMetadata.self, from: Data(contentsOf: json)),
                  !saved.filename.contains("/") else { throw invalid }
            let file = saved.filename as NSString
            let stem = file.deletingPathExtension
            let ext = file.pathExtension.isEmpty ? "mov" : file.pathExtension
            let output = child.appendingPathComponent("\(stem).\(ext)")
            guard child.lastPathComponent == "\(index)-\(stem)",
                  try output.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
            entries.append(Self(metadata: saved, copyName: "\(stem)-compressed-\(batch)-\(index).\(ext)", output: output))
        }
        return entries
    }
}

struct VerifiedReplacement: Sendable {
    let originalName: String
    let importedName: String
    private struct Snapshot: Sendable {
        let metadata: PhotoLibraryMetadata
        let albums: Set<String>
        let digest: SHA256.Digest

        static func albumIDs(_ asset: PHAsset) -> Set<String> {
            var ids = Set<String>()
            PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
                .enumerateObjects { album, _, _ in
                    if album.assetCollectionSubtype == .albumRegular { ids.insert(album.localIdentifier) }
                }
            return ids
        }

        func inspect(original: Bool) throws -> (PHAsset, PHAssetResource) {
            let label = (original ? "Original " : "Compressed copy ") + metadata.filename
            guard let asset = VerifiedReplacement.fetch(metadata.assetIdentifier) else {
                throw ReplacementError.stopped("\(label) is unavailable in Photos.")
            }
            guard !original || asset.canPerform(.delete) else {
                throw ReplacementError.stopped("Photos does not allow deletion of \(metadata.filename).")
            }
            let resources = PHAssetResource.assetResources(for: asset)
            guard asset.mediaType == .video,
                  !resources.contains(where: { $0.type == .adjustmentData || $0.type == .fullSizeVideo }),
                  let video = resources.first(where: { $0.type == .video }) else {
                throw ReplacementError.stopped("\(label) was edited or its video resource is unavailable.")
            }
            var current = PhotoLibraryMetadata(asset: asset, filename: metadata.filename)
            current.modificationDate = metadata.modificationDate
            guard current == metadata, Self.albumIDs(asset) == albums else {
                throw ReplacementError.stopped("\(label) has different metadata or album membership.")
            }
            return (asset, video)
        }

        func validate(original: Bool) async throws -> PHAsset {
            let (asset, video) = try inspect(original: original)
            if let date = metadata.modificationDate, date == asset.modificationDate { return asset }

            // A new timestamp alone cannot tell us whether the video bytes changed.
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            let current: SHA256.Digest
            do {
                try await CompressionPlan.download(video, to: temp) { _ in }
                current = try VerifiedReplacement.digest(temp)
            } catch {
                throw ReplacementError.stopped("Could not recheck \(metadata.filename). \(error.localizedDescription)")
            }
            guard current == digest else {
                throw ReplacementError.stopped("Video content changed for \(metadata.filename).")
            }
            return asset
        }
    }

    private let original: Snapshot
    private let imported: Snapshot

    static func digest(_ url: URL) throws -> SHA256.Digest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize()
    }

    private static func validateEncoding(input: URL, output: URL) async throws -> Double {
        let source = AVURLAsset(url: input)
        let encoded = AVURLAsset(url: output)
        let duration = try await source.load(.duration).seconds
        let newDuration = try await encoded.load(.duration).seconds
        let sourceAudio = try await source.loadTracks(withMediaType: .audio)
        let outputAudio = try await encoded.loadTracks(withMediaType: .audio)
        let inputBytes = try input.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let outputBytes = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let inputBytes, let outputBytes, outputBytes > 0, outputBytes < inputBytes else {
            throw ReplacementError.noSavings
        }
        guard duration > 0, newDuration > 0, abs(duration - newDuration) <= 0.1,
              sourceAudio.count == outputAudio.count,
              try await encoded.load(.isPlayable),
              try await !encoded.loadTracks(withMediaType: .video).isEmpty else {
            throw ReplacementError.invalidOutput
        }

        return newDuration
    }

    static func create(
        original: PHAsset, originalName: String, input: URL, output: URL, name: String,
        verifying: () async -> Void
    ) async throws -> Self {
        guard original.canPerform(.delete), original.mediaType == .video,
              !PHAssetResource.assetResources(for: original).contains(where: {
                  $0.type == .adjustmentData || $0.type == .fullSizeVideo
              }) else { throw ReplacementError.ineligible }

        let newDuration = try await validateEncoding(input: input, output: output)
        let albums = PHAssetCollection.fetchAssetCollectionsContaining(original, with: .album, options: nil)
        let originalSnapshot = Snapshot(metadata: PhotoLibraryMetadata(asset: original, filename: originalName),
                                        albums: Snapshot.albumIDs(original), digest: try digest(input))
        let outputDigest = try digest(output)
        var newID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            request.addResource(with: .video, fileURL: output, options: options)
            request.creationDate = original.creationDate
            request.location = original.location
            request.isFavorite = original.isFavorite
            request.isHidden = original.isHidden
            guard let placeholder = request.placeholderForCreatedAsset else { return }
            newID = placeholder.localIdentifier
            albums.enumerateObjects { album, _, _ in
                if album.assetCollectionSubtype == .albumRegular && album.canPerform(.addContent) {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                }
            }
        }

        await verifying()
        guard let newID, let copy = fetch(newID) else { throw ReplacementError.unverified(name) }
        let resource = try checkCopy(copy, original: original, name: name, newDuration: newDuration)
        let readback = input.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: readback) }
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: readback, options: nil)
        } catch {
            throw ReplacementError.unverified(name)
        }
        guard try digest(readback) == outputDigest else {
            throw ReplacementError.unverified(name)
        }
        return Self(originalName: originalName, importedName: name,
                    original: originalSnapshot,
                    imported: Snapshot(metadata: PhotoLibraryMetadata(asset: copy, filename: name),
                                       albums: Snapshot.albumIDs(copy), digest: outputDigest))
    }

    private static func checkCopy(_ copy: PHAsset, original: PHAsset, name: String,
                                  newDuration: Double) throws -> PHAssetResource {
        guard copy.localIdentifier != original.localIdentifier, copy.mediaType == .video,
              abs(copy.duration - newDuration) <= 0.1,
              copy.creationDate == original.creationDate,
              copy.location?.coordinate.latitude == original.location?.coordinate.latitude,
              copy.location?.coordinate.longitude == original.location?.coordinate.longitude,
              copy.isHidden == original.isHidden, copy.isFavorite == original.isFavorite,
              let resource = PHAssetResource.assetResources(for: copy).first(where: { $0.type == .video })
        else { throw ReplacementError.unverified(name) }

        return resource
    }

    static func recover(from folder: URL) async throws -> [Self] {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let entries = try ExportEntry.readBatch(folder)
        let videos = Dictionary(grouping: VideoLibrary.fetchVideos(), by: \.filename)
        var pairs: [Self] = []
        for entry in entries {
            try Task.checkCancellation()
            guard let matches = videos[entry.copyName], matches.count == 1,
                  let copy = fetch(matches[0].id) else {
                throw ReplacementError.stopped("Expected exactly one copy named \(entry.copyName) in Photos.")
            }
            pairs.append(try await recover(entry, copy: copy))
        }
        try checkIDs(pairs)
        return pairs
    }

    private static func recover(_ entry: ExportEntry, copy: PHAsset) async throws -> Self {
        let saved = entry.metadata
        guard let asset = fetch(saved.assetIdentifier), asset.canPerform(.delete),
              let source = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video }),
              VideoLibrary.videoFilename(source) == saved.filename else {
            throw ReplacementError.stopped("Cannot find a deletable original for \(saved.filename).")
        }
        let current = PhotoLibraryMetadata(asset: asset, filename: saved.filename)
        // The original sidecar stores ISO 8601 dates at whole-second precision.
        var expected = saved
        expected.modificationDate = current.modificationDate
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        guard try encoder.encode(current) == encoder.encode(expected) else {
            throw ReplacementError.stopped("Original metadata changed for \(saved.filename).")
        }

        let name = entry.copyName
        let resource = try checkCopy(copy, original: asset, name: name, newDuration: asset.duration)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("source").appendingPathExtension(entry.output.pathExtension)
        let output = scratch.appendingPathComponent("copy").appendingPathExtension(entry.output.pathExtension)
        try await CompressionPlan.download(resource, to: output) { _ in }
        let hash = try digest(output)
        guard try hash == digest(entry.output) else { throw ReplacementError.unverified(name) }
        try await CompressionPlan.download(source, to: input) { _ in }
        let duration = try await validateEncoding(input: input, output: output)
        guard abs(copy.duration - duration) <= 0.1 else { throw ReplacementError.unverified(name) }
        let pair = Self(originalName: saved.filename, importedName: name,
                        original: Snapshot(metadata: current, albums: Snapshot.albumIDs(asset), digest: try digest(input)),
                        imported: Snapshot(metadata: PhotoLibraryMetadata(asset: copy, filename: name),
                                           albums: Snapshot.albumIDs(copy), digest: hash))
        _ = try pair.original.inspect(original: true)
        _ = try pair.imported.inspect(original: false)
        return pair
    }

    private static func fetch(_ id: String) -> PHAsset? {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject
    }

    private static func checkIDs(_ pairs: [Self]) throws {
        let originals = Set(pairs.map(\.original.metadata.assetIdentifier))
        let copies = Set(pairs.map(\.imported.metadata.assetIdentifier))
        guard !pairs.isEmpty, originals.count == pairs.count, copies.count == pairs.count,
              originals.isDisjoint(with: copies) else {
            throw ReplacementError.stopped("Invalid or overlapping video pairs.")
        }
    }

    static func deleteOriginals(_ pairs: [Self]) async throws {
        try checkIDs(pairs)
        var checked: [(Snapshot, Bool, PHAsset)] = []
        for pair in pairs {
            checked.append((pair.original, true, try await pair.original.validate(original: true)))
            checked.append((pair.imported, false, try await pair.imported.validate(original: false)))
        }
        // Downloads can take time. Recheck the whole batch before submitting any changes.
        let assets = try checked.compactMap { snapshot, original, previous -> PHAsset? in
            let (current, _) = try snapshot.inspect(original: original)
            guard current.modificationDate == previous.modificationDate else {
                throw ReplacementError.stopped("\(snapshot.metadata.filename) changed during verification.")
            }
            return original ? current : nil
        }
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }
    }
}

private enum ReplacementError: LocalizedError {
    case ineligible, noSavings, invalidOutput
    case stopped(String)
    case unverified(String)

    var errorDescription: String? {
        switch self {
        case .ineligible: "Edited or protected video. Kept the original."
        case .noSavings: "The output did not save space. Kept the original."
        case .invalidOutput: "Playback, duration or audio checks failed. Kept the original."
        case .unverified(let name): "Could not verify \(name) after import. Check both versions in Photos."
        case .stopped(let reason): "Deletion stopped. \(reason) Review both versions in Photos."
        }
    }
}
