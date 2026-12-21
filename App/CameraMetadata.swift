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
                guard headerSize == 8 || name == "mdat" else { throw MetadataError.invalidMovie }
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

// FFmpeg can't mux some camera data sample descriptions into MP4. Preserve
// the source track boxes (including edit lists and timing) for flat movies
// with audio/video followed by data tracks. Only chunk offsets may change.
extension CameraMetadata {
    private static let movieLimit = 64 * 1024 * 1024

    private static func movie(_ file: FileHandle) throws -> (Range<UInt64>, Data) {
        let end = try file.seekToEnd()
        guard let range = try child("moov", in: 0..<end, file: file),
              range.count <= movieLimit,
              try child("mvex", in: range, file: file) == nil else { throw MetadataError.invalidMovie }
        try file.seek(toOffset: range.lowerBound)
        let bytes = try file.read(upToCount: range.count) ?? Data()
        guard bytes.count == range.count else { throw MetadataError.invalidMovie }
        return (range, bytes)
    }

    static func movieTimescale(_ url: URL) throws -> Int {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try movie(file).1.timescale()
    }

    static func restoreDataTracks(input: URL, output: URL, tracks: [Int], payloads: [URL]) throws -> Bool {
        let source = try FileHandle(forReadingFrom: input)
        defer { try? source.close() }
        let target = try FileHandle(forUpdating: output)
        defer { try? target.close() }

        let start: UInt64
        let replacement: Data
        do {
            let (_, original) = try movie(source)
            let (range, compressed) = try movie(target)
            var encoded = compressed
            guard range.upperBound == (try target.seekToEnd()),
                  try original.timescale() == encoded.timescale(),
                  let media = try child("mdat", in: 0..<(try source.seekToEnd()), file: source) else { return false }
            let old = try original.boxes("trak")
            let new = try encoded.boxes("trak")
            guard old.count > new.count, tracks == Array(new.count..<old.count),
                  payloads.count == tracks.count else { return false }
            start = range.lowerBound - 8
            var data = Data()
            var extra = Data()
            var ids = Set<Int>()
            for (index, track) in old.enumerated() {
                let id = try original.trackID(track)
                guard id > 0, ids.insert(id).inserted else { return false }
                if index < new.count {
                    guard try encoded.trackID(new[index]) == id else { return false }
                    continue
                }
                let url = payloads[index - new.count]
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size > 0, size <= 128 * 1024 * 1024 - data.count else { return false }
                let bytes = try Data(contentsOf: url)
                guard bytes.count == size else { return false }
                var copy = original.subdata(in: track)
                try copy.relocate(source: source, media: media, payload: bytes,
                                  offset: start + 8 + UInt64(data.count))
                extra += atomHeader("trak", size: copy.count + 8) + copy
                data += bytes
            }

            // Preserve video-to-timecode references when recreating the data tracks.
            for index in new.indices.reversed() {
                let refs = try original.boxes("tref", in: old[index])
                guard try encoded.boxes("tref", in: new[index]).isEmpty else { return false }
                guard refs.count <= 1 else { return false }
                if let ref = refs.first {
                    let box = original.subdata(in: (ref.lowerBound - 8)..<ref.upperBound)
                    encoded.insert(contentsOf: box, at: new[index].upperBound)
                    try encoded.put(new[index].count + 8 + box.count, at: new[index].lowerBound - 8)
                }
            }
            let header = try encoded.one("mvhd")
            guard let maxID = ids.max(), header.count >= 4 else { return false }
            try encoded.put(maxID + 1, at: header.upperBound - 4)
            encoded += extra
            guard encoded.count <= movieLimit else { return false }
            var tail = atomHeader("mdat", size: data.count + 8)
            tail += data
            tail += atomHeader("moov", size: encoded.count + 8)
            tail += encoded
            replacement = tail
        } catch {
            // Nothing has been written. The local export can still retain sidecars.
            return false
        }

        // Once writing begins any failure must abort this export.
        try target.seek(toOffset: start)
        try target.write(contentsOf: replacement)
        try target.seek(toOffset: start)
        guard try target.read(upToCount: replacement.count) == replacement else { throw MetadataError.invalidMovie }
        return true
    }
}

private extension Data {
    enum InvalidTrack: Error { case malformed }

    func word(_ at: Int, width: Int = 4) throws -> Int {
        guard at >= 0, at <= count - width else { throw InvalidTrack.malformed }
        let value = self[at..<(at + width)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let result = Int(exactly: value) else { throw InvalidTrack.malformed }
        return result
    }

    mutating func put(_ value: Int, at: Int, width: Int = 4) throws {
        guard at >= 0, at <= count - width, value >= 0,
              width == 8 || value <= UInt32.max else { throw InvalidTrack.malformed }
        Swift.withUnsafeBytes(of: UInt64(value).bigEndian) { bytes in
            replaceSubrange(at..<(at + width), with: bytes.suffix(width))
        }
    }

    func boxes(_ name: String, in parent: Range<Int>? = nil) throws -> [Range<Int>] {
        let region = parent ?? 0..<count
        var position = region.lowerBound
        var matches: [Range<Int>] = []
        while position < region.upperBound {
            let size = try word(position)
            guard size >= 8, size <= region.upperBound - position else { throw InvalidTrack.malformed }
            if self[(position + 4)..<(position + 8)].elementsEqual(name.utf8) {
                matches.append((position + 8)..<(position + size))
            }
            position += size
        }
        return matches
    }

    func one(_ name: String, in parent: Range<Int>? = nil) throws -> Range<Int> {
        let found = try boxes(name, in: parent)
        guard found.count == 1 else { throw InvalidTrack.malformed }
        return found[0]
    }

    func timescale() throws -> Int {
        let header = try one("mvhd")
        guard header.count >= 24 else { throw InvalidTrack.malformed }
        let scale = try word(header.lowerBound + (self[header.lowerBound] == 1 ? 20 : 12))
        guard scale > 0, scale <= Int32.max else { throw InvalidTrack.malformed }
        return scale
    }

    func trackID(_ track: Range<Int>) throws -> Int {
        let header = try one("tkhd", in: track)
        guard header.count >= 24 else { throw InvalidTrack.malformed }
        return try word(header.lowerBound + (self[header.lowerBound] == 1 ? 20 : 12))
    }

    mutating func relocate(source: FileHandle, media: Range<UInt64>, payload: Data, offset: UInt64) throws {
        let info = try one("minf", in: one("mdia"))
        let table = try one("stbl", in: info)
        // Only a single, self-contained media reference is safe to transplant.
        let ref = try one("dref", in: one("dinf", in: info))
        guard ref.count == 20, try word(ref.lowerBound + 4) == 1,
              try word(ref.lowerBound + 8) == 12,
              self[(ref.lowerBound + 12)..<(ref.lowerBound + 16)].elementsEqual("url ".utf8),
              try word(ref.lowerBound + 16) == 1,
              try boxes("saio", in: table).isEmpty else { throw InvalidTrack.malformed }
        let sizes = try one("stsz", in: table)
        let runs = try one("stsc", in: table)
        let offsets = try boxes("stco", in: table)
        let wide = try boxes("co64", in: table)
        let width = wide.isEmpty ? 4 : 8
        guard offsets.count + wide.count == 1, let chunks = (offsets + wide).first,
              sizes.count >= 12, runs.count >= 20, chunks.count >= 8 else { throw InvalidTrack.malformed }
        let fixed = try word(sizes.lowerBound + 4)
        let samples = try word(sizes.lowerBound + 8)
        let count = try word(chunks.lowerBound + 4)
        guard count > 0, count * width + 8 == chunks.count,
              try word(runs.lowerBound + 4) * 12 + 8 == runs.count,
              try word(runs.lowerBound + 8) == 1,
              sizes.count == 12 + (fixed == 0 ? samples * 4 : 0) else { throw InvalidTrack.malformed }

        var run = runs.lowerBound + 8
        var sample = 0
        var cursor = 0
        for chunk in 0..<count {
            if run + 12 < runs.upperBound, try word(run + 12) == chunk + 1 { run += 12 }
            let n = try word(run + 4)
            guard n > 0, n <= samples - sample else { throw InvalidTrack.malformed }
            let begin = cursor
            if fixed > 0 {
                guard n <= (payload.count - cursor) / fixed else { throw InvalidTrack.malformed }
                cursor += n * fixed
            } else {
                for i in sample..<(sample + n) {
                    cursor += try word(sizes.lowerBound + 12 + i * 4)
                }
            }
            sample += n
            let field = chunks.lowerBound + 8 + chunk * width
            let old = UInt64(try word(field, width: width))
            guard cursor <= payload.count, media.contains(old),
                  UInt64(cursor - begin) <= media.upperBound - old else { throw InvalidTrack.malformed }
            try source.seek(toOffset: old)
            guard try source.read(upToCount: cursor - begin) == payload[begin..<cursor],
                  let address = Int(exactly: offset + UInt64(begin)) else { throw InvalidTrack.malformed }
            try put(address, at: field, width: width)
        }
        guard cursor == payload.count, sample == samples, run + 12 == runs.upperBound else {
            throw InvalidTrack.malformed
        }
    }
}
