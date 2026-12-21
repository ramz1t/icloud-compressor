import AVFoundation
import Foundation

struct CameraMetadata {
    private let tags: [String: String]

    static func read(from url: URL) async throws -> Self {
        let asset = AVURLAsset(url: url)
        var tags: [String: String] = [:]
        for item in try await asset.load(.metadata) {
            let key: String
            switch item.commonKey {
            case .commonKeyMake: key = "com.apple.quicktime.make"
            case .commonKeyModel: key = "com.apple.quicktime.model"
            default:
                guard let identifier = item.identifier?.rawValue,
                      identifier.hasPrefix("mdta/com.apple.quicktime.camera.") else { continue }
                key = String(identifier.dropFirst("mdta/".count))
            }
            if let value = try await item.load(.stringValue), !value.isEmpty {
                tags[key] = value
            }
        }
        return Self(tags: tags)
    }

    var ffmpegArguments: [String] {
        tags.flatMap { key, value in ["-metadata", "\(key)=\(value)"] }
    }

    func finishExport(at url: URL) async throws {
        try Self.promoteMovieMetadata(at: url)
        let exported = try await Self.read(from: url)
        guard tags.allSatisfy({ exported.tags[$0.key] == $0.value }) else {
            throw MetadataError.missingCameraInfo
        }
    }

    // FFmpeg writes moov/udta/meta with four version/flag bytes. AVFoundation
    // recognizes QuickTime keys at moov/meta without those four bytes.
    // Rewrite only the staged output and keep every media offset unchanged.
    private static func promoteMovieMetadata(at url: URL) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        guard let movie = try child("moov", in: 0..<length, file: file) else {
            throw MetadataError.invalidMovie
        }
        if try child("meta", in: movie, file: file) != nil { return }
        guard let userData = try child("udta", in: movie, file: file),
              let metadata = try child("meta", in: userData, file: file),
              metadata.count >= 28 else { return }

        try file.seek(toOffset: metadata.lowerBound)
        let header = file.readData(ofLength: 24)
        guard header.count == 24, header.prefix(4) == Data(repeating: 0, count: 4),
              header[8..<12] == Data("hdlr".utf8), header[20..<24] == Data("mdta".utf8)
        else { return }

        // Retain any sibling atoms (for example chapter markers) inside udta.
        guard userData.count <= 64 * 1024 * 1024 else { throw MetadataError.invalidMovie }
        try file.seek(toOffset: userData.lowerBound)
        let data = file.readData(ofLength: userData.count)
        guard data.count == userData.count else { throw MetadataError.invalidMovie }
        let start = Int(metadata.lowerBound - userData.lowerBound)
        let end = Int(metadata.upperBound - userData.lowerBound)
        let siblings = data.prefix(start - 8) + data.suffix(from: end)
        let body = data[(start + 4)..<end]
        // Extend the handler's trailing name padding by four bytes to replace
        // the removed flags, retaining a valid udta even with no siblings.
        let handlerSize = body.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard handlerSize >= 32, handlerSize <= body.count else { throw MetadataError.invalidMovie }
        var replacement = atomHeader("meta", size: body.count + 12)
        replacement.append(atomHeader("hdlr", size: handlerSize + 4))
        replacement.append(body.dropFirst(8).prefix(handlerSize - 8))
        replacement.append(Data(repeating: 0, count: 4))
        replacement.append(body.dropFirst(handlerSize))
        replacement.append(atomHeader("udta", size: 8 + siblings.count))
        replacement.append(siblings)
        guard replacement.count == userData.count + 8 else { throw MetadataError.invalidMovie }
        try file.seek(toOffset: userData.lowerBound - 8)
        try file.write(contentsOf: replacement)
    }

    private static func atomHeader(_ name: String, size: Int) -> Data {
        withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) } + Data(name.utf8)
    }

    private static func child(_ name: String, in parent: Range<UInt64>, file: FileHandle) throws -> Range<UInt64>? {
        var offset = parent.lowerBound
        while offset < parent.upperBound {
            try file.seek(toOffset: offset)
            let header = file.readData(ofLength: 8)
            guard header.count == 8 else { throw MetadataError.invalidMovie }
            var size = header.prefix(4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            var headerSize: UInt64 = 8
            if size == 1 {
                let extended = file.readData(ofLength: 8)
                guard extended.count == 8 else { throw MetadataError.invalidMovie }
                size = extended.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                headerSize = 16
            } else if size == 0 {
                size = parent.upperBound - offset
            }
            guard size >= headerSize, size <= parent.upperBound - offset else { throw MetadataError.invalidMovie }
            if header.suffix(4) == Data(name.utf8) {
                guard headerSize == 8 else { throw MetadataError.invalidMovie }
                return (offset + headerSize)..<(offset + size)
            }
            offset += size
        }
        return nil
    }

    private enum MetadataError: LocalizedError {
        case invalidMovie, missingCameraInfo
        var errorDescription: String? {
            switch self {
            case .invalidMovie: "Could not safely update the exported video’s metadata."
            case .missingCameraInfo: "Camera metadata changed during compression. The original was kept."
            }
        }
    }
}
