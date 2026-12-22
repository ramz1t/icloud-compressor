import Foundation
import Photos

struct LibraryVideo: Identifiable, Sendable {
    let id: String
    let filename: String
    let creationDate: Date?
    let duration: TimeInterval
    let pixelWidth: Int
    let pixelHeight: Int
    let fileSizeBytes: Int?

    var pixelCount: Int? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        return pixelWidth * pixelHeight
    }

    var pixelDimensions: String? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        return "\(pixelWidth) × \(pixelHeight)"
    }

    var resolutionLabel: String? {
        let longEdge = max(pixelWidth, pixelHeight)
        let shortEdge = min(pixelWidth, pixelHeight)

        switch (longEdge, shortEdge) {
        case (7680, 4320), (8192, 4320): return "8K"
        case (5120, 2880): return "5K"
        case (3840, 2160), (4096, 2160): return "4K"
        case (2560, 1440): return "1440p"
        case (2048, 1080): return "2K"
        case (1920, 1080): return "1080p"
        case (1280, 720): return "720p"
        case (640, 480), (720, 480), (854, 480): return "480p"
        default: return pixelDimensions
        }
    }
}

extension Sequence where Element == LibraryVideo {
    var totalVideoSize: String? {
        var sum: Int64 = 0
        for video in self {
            guard let size = video.fileSizeBytes else { return nil }
            let (next, overflow) = sum.addingReportingOverflow(Int64(size))
            guard !overflow else { return nil }
            sum = next
        }
        return ByteCountFormatter.string(fromByteCount: sum, countStyle: .file)
    }
}

extension Array where Element == LibraryVideo {
    func sizeSummary(selected ids: Set<LibraryVideo.ID>) -> String {
        let total = totalVideoSize
        if ids.isEmpty || ids.count == count {
            return total.map { "\($0) total" } ?? "Size unavailable"
        }
        let selected = lazy.filter { ids.contains($0.id) }.totalVideoSize
        switch (selected, total) {
        case let (size?, all?): return "\(size) of \(all)"
        case let (size?, nil): return "\(size) selected"
        default: return "Size unavailable"
        }
    }
}

enum VideoLibrary {
    static func fetchVideos() -> [LibraryVideo] {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        let assets = PHAsset.fetchAssets(with: .video, options: options)
        var videos: [LibraryVideo] = []
        videos.reserveCapacity(assets.count)

        assets.enumerateObjects { asset, _, _ in
            autoreleasepool {
                let resource = PHAssetResource.assetResources(for: asset).first { $0.type == .video }
                videos.append(LibraryVideo(
                    id: asset.localIdentifier,
                    filename: resource.flatMap(videoFilename) ?? asset.localIdentifier,
                    creationDate: asset.creationDate,
                    duration: asset.duration,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    fileSizeBytes: resource.flatMap(videoFileSize)
                ))
            }
        }

        return videos
    }

    private static func videoFilename(_ resource: PHAssetResource) -> String? {
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            return resource.filename
        } else {
            return resource.originalFilename
        }
        #else
        return resource.originalFilename
        #endif
    }

    private static func videoFileSize(_ resource: PHAssetResource) -> Int? {
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            return resource.dataSize
        }
        #endif
        return nil
    }
}
