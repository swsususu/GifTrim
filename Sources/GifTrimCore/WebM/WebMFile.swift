import Foundation

/// Video codecs that can appear in WebM/Matroska and that libvpx understands.
enum WebMCodec: String, Sendable {
    case vp8 = "V_VP8"
    case vp9 = "V_VP9"

    var displayName: String {
        switch self {
        case .vp8: return "VP8"
        case .vp9: return "VP9"
        }
    }
}

struct WebMInfo: Sendable {
    var codec: WebMCodec
    /// Coded size in pixels. WebM rarely carries rotation, so decoded frames are upright.
    var width: Int
    var height: Int
    /// Seconds.
    var duration: Double
    /// Frames per second, from DefaultDuration when present, otherwise from block timestamps.
    var frameRate: Double
    /// Seconds per frame; also used for the last frame's duration.
    var frameDuration: Double
    var frameCount: Int
    /// 0 = BT.601, 1 = BT.709, 2 = BT.2020; -1 = unspecified (browsers assume BT.601 for VP8).
    var matrix: Int
    var fullRange: Bool
}

/// One compressed video frame inside the file.
struct WebMSample: Sendable {
    /// Absolute byte range in `WebMFile.data`.
    var offset: Int
    var size: Int
    /// Presentation time in seconds.
    var timestamp: Double
    var isKeyframe: Bool
}

/// A parsed WebM (Matroska subset) file: metadata plus a sequential frame reader.
///
/// GifTrim decodes WebM front-to-back once into a temporary H.264 movie (see `WebMTranscoder`);
/// every preview and export then goes through AVFoundation like any other video. This keeps the
/// format support confined to a demuxer and a decoder, with no changes to the rest of the pipeline.
final class WebMFile: @unchecked Sendable {
    let url: URL
    let info: WebMInfo
    /// Memory-mapped file contents; samples reference byte ranges in it.
    var data: Data { parser.data }

    private let parser: WebMParser

    /// True when the file starts with an EBML header (WebM or Matroska).
    static func looksLikeWebM(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4)) ?? Data()
        return head.count == 4 && head[head.startIndex] == 0x1A && head[head.startIndex + 1] == 0x45
            && head[head.startIndex + 2] == 0xDF && head[head.startIndex + 3] == 0xA3
    }

    init(url: URL) throws {
        self.url = url
        let parser = try WebMParser(url: url)
        self.parser = parser
        self.info = parser.info
    }

    /// Iterates every video frame in file (decode) order.
    func forEachSample(_ body: (WebMSample) -> Void) throws {
        try parser.forEachSample(body)
    }
}

// MARK: - Parser

private final class WebMParser {
    let data: Data
    private(set) var info: WebMInfo!

    private var segmentStart = 0
    private var segmentEnd = 0
    private var trackNumber: UInt64 = 0
    private var timecodeScale: Int64 = 1_000_000
    private var lacedFrameDuration = 0.04

    private enum ID {
        static let ebml: UInt32 = 0x1A45DFA3
        static let docType: UInt32 = 0x4282
        static let segment: UInt32 = 0x18538067
        static let seekHead: UInt32 = 0x114D9B74
        static let info: UInt32 = 0x1549A966
        static let tracks: UInt32 = 0x1654AE6B
        static let cluster: UInt32 = 0x1F43B675
        static let cues: UInt32 = 0x1C53BB6B
        static let tags: UInt32 = 0x1254C367
        static let chapters: UInt32 = 0x1043A770
        static let attachments: UInt32 = 0x1941A469
        static let void: UInt32 = 0xEC

        static let timecodeScale: UInt32 = 0x2AD7B1
        static let duration: UInt32 = 0x4489

        static let trackEntry: UInt32 = 0xAE
        static let trackNumber: UInt32 = 0xD7
        static let trackType: UInt32 = 0x83
        static let codecID: UInt32 = 0x86
        static let defaultDuration: UInt32 = 0x23E383
        static let video: UInt32 = 0xE0
        static let pixelWidth: UInt32 = 0xB0
        static let pixelHeight: UInt32 = 0xBA
        static let displayWidth: UInt32 = 0x54B0
        static let displayHeight: UInt32 = 0x54BA
        static let colour: UInt32 = 0x55B0
        static let matrixCoefficients: UInt32 = 0x55B1
        static let range: UInt32 = 0x55B9

        static let timecode: UInt32 = 0xE7
        static let simpleBlock: UInt32 = 0xA3
        static let blockGroup: UInt32 = 0xA0
        static let block: UInt32 = 0xA1
        static let referenceBlock: UInt32 = 0xFB
    }

    /// Segment-level elements that terminate an unknown-size cluster.
    private static let segmentLevelIDs: Set<UInt32> = [
        ID.cluster, ID.cues, ID.tags, ID.chapters, ID.attachments, ID.seekHead,
        ID.info, ID.tracks, ID.void,
    ]

    private struct Element {
        let id: UInt32
        let payload: Int
        /// nil for elements with an "unknown size" (streamed/segmented files).
        let size: Int?
        let end: Int
    }

    private struct VideoTrack {
        var number: UInt64
        var codecID: String
        var width: Int
        var height: Int
        var defaultDuration: Int64?
        var matrix: Int
        var fullRange: Bool
    }

    private enum ParseError: Error {
        case malformed
    }

    init(url: URL) throws {
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw GifTrimError.webMFailed("无法读取文件")
        }
        try parse()
    }

    // MARK: - Opening

    private func parse() throws {
        guard data.count >= 8 else { throw GifTrimError.webMFailed("文件为空或已损坏") }
        guard let header = try? element(at: 0, parentEnd: data.count), header.id == ID.ebml else {
            throw GifTrimError.webMFailed("不是有效的 WebM 文件")
        }
        let docType = (try? readString(header, id: ID.docType)) ?? ""
        guard docType == "webm" || docType == "matroska" else {
            throw GifTrimError.webMFailed("不是 WebM/Matroska 文件")
        }

        // Find the Segment (usually the only top-level element after the EBML header).
        var segment: Element?
        var cursor = 0
        while cursor < data.count {
            guard let e = try? element(at: cursor, parentEnd: data.count) else { break }
            if e.id == ID.segment { segment = e; break }
            guard e.size != nil else { break }
            cursor = e.end
        }
        guard let segment else { throw GifTrimError.webMFailed("文件在 EBML 头之后结束") }
        segmentStart = segment.payload
        segmentEnd = segment.end

        // Pass 1: stream description (Info + Tracks). Clusters are skipped as opaque elements.
        var declaredDuration: Double?
        var videoTrack: VideoTrack?
        var cursor2 = segmentStart
        while cursor2 < segmentEnd {
            guard let e = try? element(at: cursor2, parentEnd: segmentEnd) else { break }
            switch e.id {
            case ID.info:
                if let v = try? readUInt(e, id: ID.timecodeScale),
                   v > 0, v <= UInt64(Int64.max) {
                    timecodeScale = Int64(v)
                }
                if let d = try? readDouble(e, id: ID.duration) { declaredDuration = d }
            case ID.tracks:
                if videoTrack == nil { videoTrack = try parseVideoTrack(e) }
            case ID.cluster:
                // Tracks always precede clusters; stop early to avoid walking a long recording.
                cursor2 = segmentEnd
                continue
            default:
                break
            }
            guard e.size != nil else { break }
            cursor2 = e.end
        }
        guard let video = videoTrack else { throw GifTrimError.noVideoTrack }
        guard let codec = WebMCodec(rawValue: video.codecID) else {
            throw GifTrimError.unsupportedCodec(video.codecID.replacingOccurrences(of: "V_", with: ""))
        }
        guard video.width > 0, video.height > 0 else {
            throw GifTrimError.webMFailed("视频轨没有有效尺寸")
        }
        if let ns = video.defaultDuration, ns > 0 { lacedFrameDuration = Double(ns) / 1_000_000_000 }
        trackNumber = video.number

        // Pass 2: frame count / duration / frame rate from the blocks themselves. Info.Duration is
        // often absent; the blocks are authoritative for what can actually be decoded.
        var count = 0
        var lastTimestamp = 0.0
        var deltas: [Double] = []
        var previous: Double?
        try forEachSample { sample in
            count += 1
            if sample.timestamp > lastTimestamp { lastTimestamp = sample.timestamp }
            if let p = previous, sample.timestamp > p, deltas.count < 400 {
                deltas.append(sample.timestamp - p)
            }
            previous = sample.timestamp
        }
        guard count > 0 else { throw GifTrimError.webMFailed("视频轨没有帧") }

        let defaultFrameDuration = video.defaultDuration.flatMap { $0 > 0 ? Double($0) / 1_000_000_000 : nil }
        let medianDelta: Double? = deltas.isEmpty ? nil : {
            let sorted = deltas.sorted()
            return sorted[sorted.count / 2]
        }()
        let frameDuration = defaultFrameDuration ?? medianDelta ?? 0.04
        let safeFrameDuration = max(0.001, frameDuration)
        let declaredSeconds = declaredDuration.map { $0 * Double(timecodeScale) / 1_000_000_000 }
        let duration = max(lastTimestamp + safeFrameDuration, declaredSeconds ?? 0)
        let rate = 1 / safeFrameDuration

        info = WebMInfo(codec: codec, width: video.width, height: video.height,
                        duration: duration.isFinite ? duration : lastTimestamp + safeFrameDuration,
                        frameRate: rate.isFinite ? rate : 30,
                        frameDuration: safeFrameDuration, frameCount: count,
                        matrix: video.matrix, fullRange: video.fullRange)
    }

    // MARK: - Samples

    /// Iterates every video frame in file (decode) order.
    func forEachSample(_ body: (WebMSample) -> Void) throws {
        var cursor = segmentStart
        while cursor < segmentEnd {
            guard let e = try? element(at: cursor, parentEnd: segmentEnd) else { return }
            if e.id == ID.cluster {
                let next = scanCluster(e) { sample in
                    // Empty laces would otherwise be handed to the decoder as zero-byte packets.
                    if sample.size > 0 { body(sample) }
                }
                cursor = next > cursor ? next : (e.size == nil ? segmentEnd : e.end)
            } else {
                guard e.size != nil else { return }
                cursor = e.end
            }
        }
    }

    /// Parses one cluster and returns the offset just past it. Handles unknown-size clusters.
    private func scanCluster(_ cluster: Element, body: (WebMSample) -> Void) -> Int {
        var p = cluster.payload
        var timecode: Int64 = 0
        while p < cluster.end {
            if cluster.size == nil, p != cluster.payload,
               let id = try? peekID(at: p), Self.segmentLevelIDs.contains(id) {
                return p
            }
            guard let e = try? element(at: p, parentEnd: cluster.end) else { break }
            switch e.id {
            case ID.timecode:
                if let v = try? readUInt(e), v <= UInt64(Int64.max) { timecode = Int64(v) }
            case ID.simpleBlock:
                parseBlock(e, clusterTimecode: timecode, isKeyframeOverride: nil, body: body)
            case ID.blockGroup:
                parseBlockGroup(e, clusterTimecode: timecode, body: body)
            default:
                break
            }
            guard e.size != nil else { break }
            p = e.end
        }
        return cluster.end
    }

    private func parseBlockGroup(_ group: Element, clusterTimecode: Int64,
                                 body: (WebMSample) -> Void) {
        var block: Element?
        var hasReference = false
        var p = group.payload
        while p < group.end {
            guard let e = try? element(at: p, parentEnd: group.end) else { break }
            if e.id == ID.block { block = e }
            if e.id == ID.referenceBlock { hasReference = true }
            guard e.size != nil else { break }
            p = e.end
        }
        guard let block else { return }
        parseBlock(block, clusterTimecode: clusterTimecode, isKeyframeOverride: !hasReference, body: body)
    }

    /// Reads the block header, lacing table and per-frame timestamps, emitting one sample per frame.
    private func parseBlock(_ block: Element, clusterTimecode: Int64, isKeyframeOverride: Bool?,
                            body: (WebMSample) -> Void) {
        let end = block.end
        var p = block.payload
        guard let (track, n) = readVint(at: p, end: end) else { return }
        p += n
        guard track == trackNumber, p + 3 <= end else { return }
        let relative = Int16(bitPattern: UInt16(data[p]) << 8 | UInt16(data[p + 1]))
        p += 2
        let flags = data[p]
        p += 1
        let absolute = clusterTimecode.addingReportingOverflow(Int64(relative))
        guard !absolute.overflow else { return }
        let timestamp = Double(absolute.partialValue) * Double(timecodeScale) / 1_000_000_000
        let keyframe = isKeyframeOverride ?? ((flags & 0x80) != 0)
        let lacing = (flags >> 1) & 0x03
        guard lacing != 0 else {
            body(WebMSample(offset: p, size: end - p, timestamp: timestamp, isKeyframe: keyframe))
            return
        }

        // Laced block: a count byte, then the sizes of all but the final frame.
        guard p < end else { return }
        let frameCount = Int(data[p]) + 1
        p += 1
        guard frameCount > 0 else { return }
        var sizes: [Int] = []
        switch lacing {
        case 1: // Xiph: sizes are sums of 0xFF-terminated byte runs.
            for _ in 0..<(frameCount - 1) {
                var size = 0
                var finished = false
                while p < end {
                    let byte = data[p]
                    p += 1
                    size += Int(byte)
                    if byte != 255 { finished = true; break }
                }
                guard finished else { return }
                sizes.append(size)
            }
        case 2: // Fixed: one size for every frame.
            let remaining = end - p
            guard remaining % frameCount == 0 else { return }
            sizes = Array(repeating: remaining / frameCount, count: frameCount - 1)
        case 3: // EBML: first size is unsigned, the rest are signed deltas.
            var previous = 0
            for i in 0..<(frameCount - 1) {
                guard let (value, length) = readVint(at: p, end: end) else { return }
                p += length
                if i == 0 {
                    previous = Int(value)
                } else {
                    let bias = Int64(1) << Int64(7 * length - 1)
                    previous += Int(Int64(value) - (bias - 1))
                }
                guard previous >= 0 else { return }
                sizes.append(previous)
            }
        default:
            return
        }
        var offset = p
        for i in 0..<frameCount {
            let size = i < sizes.count ? sizes[i] : (end - offset)
            guard size >= 0, offset + size <= end else { return }
            let frameTs = timestamp + Double(i) * lacedFrameDuration
            body(WebMSample(offset: offset, size: size, timestamp: frameTs,
                            isKeyframe: keyframe && i == 0))
            offset += size
        }
    }

    // MARK: - Track metadata

    private func parseVideoTrack(_ tracks: Element) throws -> VideoTrack? {
        var p = tracks.payload
        while p < tracks.end {
            guard let e = try? element(at: p, parentEnd: tracks.end) else { break }
            if e.id == ID.trackEntry, let track = try? parseTrackEntry(e) { return track }
            guard e.size != nil else { break }
            p = e.end
        }
        return nil
    }

    private func parseTrackEntry(_ entry: Element) throws -> VideoTrack? {
        var trackType: UInt64 = 0
        var number: UInt64 = 0
        var codecID = ""
        var defaultDuration: Int64?
        var width = 0, height = 0
        var matrix = -1
        var fullRange = false
        var p = entry.payload
        while p < entry.end {
            guard let e = try? element(at: p, parentEnd: entry.end) else { break }
            switch e.id {
            case ID.trackType:
                trackType = (try? readUInt(e)) ?? 0
            case ID.trackNumber:
                number = (try? readUInt(e)) ?? 0
            case ID.codecID:
                codecID = (try? readString(e)) ?? ""
            case ID.defaultDuration:
                if let v = try? readUInt(e), v <= UInt64(Int64.max) { defaultDuration = Int64(v) }
            case ID.video:
                var q = e.payload
                while q < e.end {
                    guard let child = try? element(at: q, parentEnd: e.end) else { break }
                    switch child.id {
                    case ID.pixelWidth:
                        width = Int((try? readUInt(child)) ?? 0)
                    case ID.pixelHeight:
                        height = Int((try? readUInt(child)) ?? 0)
                    case ID.displayWidth, ID.displayHeight:
                        break // Anamorphic display size is rare; GIF output uses coded pixels.
                    case ID.colour:
                        var c = child.payload
                        while c < child.end {
                            guard let colour = try? element(at: c, parentEnd: child.end) else { break }
                            if colour.id == ID.matrixCoefficients, let v = try? readUInt(colour) {
                                matrix = Self.matrixIndex(from: v)
                            } else if colour.id == ID.range, let v = try? readUInt(colour) {
                                fullRange = v == 2
                            }
                            guard colour.size != nil else { break }
                            c = colour.end
                        }
                    default:
                        break
                    }
                    guard child.size != nil else { break }
                    q = child.end
                }
            default:
                break
            }
            guard e.size != nil else { break }
            p = e.end
        }
        guard trackType == 1, number > 0, !codecID.isEmpty, width > 0, height > 0 else { return nil }
        return VideoTrack(number: number, codecID: codecID, width: width, height: height,
                          defaultDuration: defaultDuration, matrix: matrix, fullRange: fullRange)
    }

    private static func matrixIndex(from value: UInt64) -> Int {
        switch value {
        case 1: return 1 // BT.709
        case 5, 6: return 0 // BT.470BG / SMPTE 170M (BT.601)
        case 9, 10: return 2 // BT.2020 non-constant / constant
        default: return -1
        }
    }

    // MARK: - EBML primitives

    private func readVint(at offset: Int, end: Int) -> (UInt64, Int)? {
        guard offset < end, offset < data.count else { return nil }
        let first = data[offset]
        guard first != 0 else { return nil }
        var length = 1
        var mask: UInt8 = 0x80
        while length <= 8, (first & mask) == 0 {
            mask >>= 1
            length += 1
        }
        guard length <= 8, offset + length <= end else { return nil }
        var value = UInt64(first & UInt8(Int(0xFF) >> length))
        for i in 1..<length {
            value = (value << 8) | UInt64(data[offset + i])
        }
        return (value, length)
    }

    private func peekID(at offset: Int) throws -> UInt32 {
        guard offset < data.count else { throw ParseError.malformed }
        let first = data[offset]
        var length = 1
        var mask: UInt8 = 0x80
        while length <= 4, (first & mask) == 0 {
            mask >>= 1
            length += 1
        }
        guard length <= 4, offset + length <= data.count else { throw ParseError.malformed }
        var value: UInt32 = 0
        for i in 0..<length {
            value = (value << 8) | UInt32(data[offset + i])
        }
        return value
    }

    private func element(at offset: Int, parentEnd: Int) throws -> Element {
        guard offset < parentEnd, offset < data.count else { throw ParseError.malformed }
        let id = try peekID(at: offset)
        let first = data[offset]
        var length = 1
        var mask: UInt8 = 0x80
        while length <= 4, (first & mask) == 0 {
            mask >>= 1
            length += 1
        }
        let sizeOffset = offset + length
        guard let (rawSize, sizeLength) = readVint(at: sizeOffset, end: parentEnd) else {
            throw ParseError.malformed
        }
        let payload = sizeOffset + sizeLength
        let allOnes = rawSize == (UInt64(1) << UInt64(7 * sizeLength)) - 1
        if allOnes {
            return Element(id: id, payload: payload, size: nil, end: parentEnd)
        }
        guard let size = Int(exactly: rawSize), payload + size <= parentEnd,
              payload + size <= data.count else {
            throw ParseError.malformed
        }
        return Element(id: id, payload: payload, size: size, end: payload + size)
    }

    private func children(of element: Element) throws -> [Element] {
        var result: [Element] = []
        var p = element.payload
        while p < element.end {
            let e = try self.element(at: p, parentEnd: element.end)
            result.append(e)
            guard e.size != nil else { break }
            p = e.end
        }
        return result
    }

    private func readUInt(_ element: Element, id: UInt32? = nil) throws -> UInt64 {
        if let id {
            guard let child = try children(of: element).first(where: { $0.id == id }) else {
                throw ParseError.malformed
            }
            return try readUInt(child)
        }
        guard let size = element.size, size > 0, size <= 8 else { throw ParseError.malformed }
        var value: UInt64 = 0
        for i in 0..<size {
            value = (value << 8) | UInt64(data[element.payload + i])
        }
        return value
    }

    private func readDouble(_ element: Element, id: UInt32) throws -> Double? {
        guard let child = try children(of: element).first(where: { $0.id == id }),
              let size = child.size else { return nil }
        let p = child.payload
        if size == 4 {
            let bits = UInt32(data[p]) << 24 | UInt32(data[p + 1]) << 16
                | UInt32(data[p + 2]) << 8 | UInt32(data[p + 3])
            return Double(Float(bitPattern: bits))
        }
        if size == 8 {
            var bits: UInt64 = 0
            for i in 0..<8 { bits = (bits << 8) | UInt64(data[p + i]) }
            return Double(bitPattern: bits)
        }
        return nil
    }

    private func readString(_ element: Element) throws -> String {
        guard let size = element.size, size > 0 else { return "" }
        var bytes = data.subdata(in: element.payload..<(element.payload + size))
        if let zero = bytes.firstIndex(of: 0) { bytes = bytes[..<zero] }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func readString(_ element: Element, id: UInt32) throws -> String? {
        guard let child = try children(of: element).first(where: { $0.id == id }) else { return nil }
        return try readString(child)
    }
}
