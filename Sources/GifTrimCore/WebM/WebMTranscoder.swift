import AVFoundation
import Accelerate
import CoreVideo
import Foundation

/// Decodes a WebM file into a temporary H.264 movie so AVFoundation can preview and export it.
///
/// AVFoundation cannot demux WebM, and building a second frame pipeline just for previews would
/// touch the whole app. Decoding once up front (a few seconds for a long screen recording) gives
/// us frame-accurate seeking, hardware previews and the existing export path for free.
enum WebMTranscoder {
    /// Writes a temporary .mov next to the system temp directory and returns its URL.
    /// The caller owns the file and must delete it when the source is released.
    static func makeMovie(from file: WebMFile, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let url = try makeMovieSync(file: file, progress: progress)
                    continuation.resume(returning: url)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func makeMovieSync(file: WebMFile,
                                      progress: @escaping @Sendable (Double) -> Void) throws -> URL {
        let info = file.info
        guard info.codec == .vp8 || info.codec == .vp9 else {
            throw GifTrimError.unsupportedCodec(info.codec.displayName)
        }
        // 4:2:0 requires even dimensions; VP8/VP9 streams should already satisfy this. The upper
        // bound also keeps `width * height` and the pixel-buffer allocation from overflowing.
        guard info.width >= 2, info.height >= 2, info.width <= 16384, info.height <= 16384 else {
            throw GifTrimError.webMFailed("视频尺寸无效")
        }
        guard info.width % 2 == 0, info.height % 2 == 0 else {
            throw GifTrimError.webMFailed("视频尺寸为奇数，无法转换为 GIF")
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("giftrim-webm-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: url)
        // The caller owns the proxy on success; every failure path cleans it up here.
        var keepFile = false
        defer { if !keepFile { try? FileManager.default.removeItem(at: url) } }

        let width = info.width
        let height = info.height
        let fps = min(max(info.frameRate, 1), 120)
        let pixelFormat = info.fullRange
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        } catch {
            throw GifTrimError.webMFailed(error.localizedDescription)
        }

        // ~0.1 bits per pixel per frame: visually transparent for GIF purposes, and small enough
        // that a 2160p clip does not fill the disk.
        let bitrate = Int(min(40_000_000, max(2_000_000, Double(width * height) * fps * 0.10)))
        let color = colorProperties(matrix: info.matrix)
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoMaxKeyFrameIntervalKey: max(1, Int(fps.rounded())),
            AVVideoAllowFrameReorderingKey: false,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ]
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        if !color.isEmpty { settings[AVVideoColorPropertiesKey] = color }

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
                                                           sourcePixelBufferAttributes: attributes)
        guard writer.canAdd(input) else { throw GifTrimError.webMFailed("无法写入临时视频") }
        writer.add(input)
        guard writer.startWriting() else {
            throw GifTrimError.webMFailed(writer.error?.localizedDescription ?? "无法创建临时视频")
        }
        writer.startSession(atSourceTime: .zero)

        var decoder: VPXDecoder?
        var written = 0
        var lastPtsMs: Int64 = -1
        var failure: Error?
        var lastReport = Date.distantPast
        let totalFrames = max(1, info.frameCount)
        let frameDurationMs = max(1, Int64((info.frameDuration * 1000).rounded()))
        progress(0)

        do {
            decoder = try VPXDecoder(codec: info.codec)
            try file.data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { throw GifTrimError.webMFailed("文件为空") }
                try file.forEachSample { sample in
                    if failure != nil { return }
                    let rawPts = (sample.timestamp * 1000).rounded()
                    var pts: Int64 = rawPts.isFinite ? Int64(max(0, min(rawPts, 9e15))) : 0
                    if pts < 0 { pts = 0 }
                    do {
                        try decoder?.decode(bytes: base.advanced(by: sample.offset), count: sample.size,
                                            timestampMs: pts) { frame in
                            guard failure == nil else { return }
                            do {
                                var framePts = frame.timestampMs
                                if framePts <= lastPtsMs { framePts = lastPtsMs + 1 }
                                waitForWriter(input, writer)
                                let buffer = try pixelBuffer(from: frame, adaptor: adaptor,
                                                             matrix: info.matrix)
                                guard adaptor.append(buffer, withPresentationTime: CMTime(value: framePts, timescale: 1000)) else {
                                    throw writer.error ?? GifTrimError.webMFailed("写入临时视频失败")
                                }
                                lastPtsMs = framePts
                                written += 1
                                let now = Date()
                                if now.timeIntervalSince(lastReport) > 0.1 {
                                    lastReport = now
                                    progress(min(0.99, Double(written) / Double(totalFrames)))
                                }
                            } catch {
                                failure = error
                            }
                        }
                    } catch {
                        failure = error
                    }
                }
            }
        } catch {
            failure = error
        }

        if let failure {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw failure
        }
        guard written > 0 else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw GifTrimError.webMFailed("没有可解码的视频帧")
        }
        guard writer.status == .writing else {
            let error = writer.error
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw GifTrimError.webMFailed(error?.localizedDescription ?? "临时视频写入中止")
        }

        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: lastPtsMs + frameDurationMs, timescale: 1000))
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        guard writer.status == .completed else {
            let error = writer.error
            try? FileManager.default.removeItem(at: url)
            throw GifTrimError.webMFailed(error?.localizedDescription ?? "临时视频写入失败")
        }
        keepFile = true
        progress(1)
        return url
    }

    /// Blocks until the encoder accepts more frames. Called from a background queue; the writer
    /// runs a finite pipeline, so this never waits indefinitely for a live source.
    private static func waitForWriter(_ input: AVAssetWriterInput, _ writer: AVAssetWriter) {
        while !input.isReadyForMoreMediaData {
            if writer.status != .writing { return }
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    /// Copies the libvpx planes into an IOSurface-backed bi-planar 4:2:0 pixel buffer.
    private static func pixelBuffer(from frame: VPXFrame,
                                    adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                    matrix: Int) throws -> CVPixelBuffer {
        guard frame.bitDepth == 8 else {
            throw GifTrimError.unsupportedBitDepth(frame.bitDepth)
        }
        guard let pool = adaptor.pixelBufferPool else {
            throw GifTrimError.webMFailed("无法分配视频帧缓冲")
        }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let buffer = out else {
            throw GifTrimError.webMFailed("无法分配视频帧缓冲")
        }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
            throw GifTrimError.webMFailed("无法访问视频帧缓冲")
        }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let copyWidth = min(width, frame.width)
        let copyHeight = min(height, frame.height)
        for row in 0..<copyHeight {
            memcpy(yBase.advanced(by: row * yRow), frame.y.advanced(by: row * frame.yStride), copyWidth)
        }
        let chromaWidth = min((width + 1) / 2, (frame.width + 1) / 2)
        let chromaHeight = min((height + 1) / 2, (frame.height + 1) / 2)
        // Interleave the separate U/V planes into the bi-planar CbCr plane with SIMD-width copies.
        var uPlane = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: frame.u),
                                   height: vImagePixelCount(chromaHeight),
                                   width: vImagePixelCount(chromaWidth), rowBytes: frame.uStride)
        var vPlane = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: frame.v),
                                   height: vImagePixelCount(chromaHeight),
                                   width: vImagePixelCount(chromaWidth), rowBytes: frame.vStride)
        let uv = uvBase.assumingMemoryBound(to: UInt8.self)
        withUnsafePointer(to: &uPlane) { uPointer in
            withUnsafePointer(to: &vPlane) { vPointer in
                var sources: [UnsafePointer<vImage_Buffer>?] = [uPointer, vPointer]
                var destinations: [UnsafeMutableRawPointer?] = [UnsafeMutableRawPointer(uv),
                                                                UnsafeMutableRawPointer(uv.advanced(by: 1))]
                _ = vImageConvert_PlanarToChunky8(&sources, &destinations, 2, 2,
                                                  vImagePixelCount(chromaWidth),
                                                  vImagePixelCount(chromaHeight), uvRow, vImage_Flags(kvImageNoFlags))
            }
        }

        let matrixKey: CFString = switch matrix {
        case 1: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case 2: kCVImageBufferYCbCrMatrix_ITU_R_2020
        default: kCVImageBufferYCbCrMatrix_ITU_R_601_4
        }
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrixKey, .shouldPropagate)
        // BT.601's SMPTE-C primaries map to the "Composite NTSC" ICC profile in Core Image,
        // which visibly shifts saturated colors when previews/exports convert to sRGB. BT.601 and
        // BT.709 primaries are nearly identical for SDR content, so label the proxy as BT.709 and
        // keep the BT.601 YCbCr matrix: the decoder produces the same RGB, and Core Image's
        // 709 -> sRGB conversion is (correctly) almost the identity.
        let primaries: CFString = switch matrix {
        case 1: kCVImageBufferColorPrimaries_ITU_R_709_2
        case 2: kCVImageBufferColorPrimaries_ITU_R_2020
        default: kCVImageBufferColorPrimaries_ITU_R_709_2
        }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return buffer
    }

    private static func colorProperties(matrix: Int) -> [String: Any] {
        switch matrix {
        case 1:
            return [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        case 2:
            return [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        default:
            // See the note in `pixelBuffer` about SMPTE-C vs BT.709 primaries.
            return [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_601_4]
        }
    }
}
