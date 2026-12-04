import CVpx
import Foundation

/// One decoded picture borrowed from libvpx. Pointers are only valid during the callback.
struct VPXFrame {
    let y: UnsafePointer<UInt8>
    let u: UnsafePointer<UInt8>
    let v: UnsafePointer<UInt8>
    let yStride: Int
    let uStride: Int
    let vStride: Int
    let width: Int
    let height: Int
    let bitDepth: Int
    let fullRange: Bool
    /// 0 = BT.601, 1 = BT.709, 2 = BT.2020, -1 = unknown.
    let matrix: Int
    let timestampMs: Int64
}

/// Thin Swift wrapper around the libvpx decoder bridge (`CVpx`).
final class VPXDecoder {
    private let handle: OpaquePointer
    private var frameHandler: ((VPXFrame) throws -> Void)?
    private var pendingError: Error?

    init(codec: WebMCodec) throws {
        guard let handle = gvpx_decoder_create(codec == .vp9 ? 1 : 0, 1) else {
            throw GifTrimError.webMFailed("无法初始化 \(codec.displayName) 解码器")
        }
        self.handle = handle
    }

    deinit {
        gvpx_decoder_destroy(handle)
    }

    /// Decodes one compressed frame. libvpx may emit several pictures (VP9 superframes) or none
    /// (alt-ref frames); each picture is passed to `onFrame` while its planes remain valid.
    func decode(bytes: UnsafeRawPointer, count: Int, timestampMs: Int64,
                onFrame: @escaping (VPXFrame) throws -> Void) throws {
        pendingError = nil
        frameHandler = onFrame
        defer { frameHandler = nil }
        let result = gvpx_decoder_decode(handle, bytes.assumingMemoryBound(to: UInt8.self), count,
                                        timestampMs, vpxFrameCallback, Unmanaged.passUnretained(self).toOpaque())
        if let pendingError { throw pendingError }
        guard result == 0 else {
            let message = String(cString: gvpx_decoder_error(handle))
            throw GifTrimError.webMFailed(message.isEmpty ? "无法解码视频帧" : message)
        }
    }

    fileprivate func handle(_ raw: GVpxFrame) {
        guard pendingError == nil, let frameHandler,
              let y = raw.y, let u = raw.u, let v = raw.v else { return }
        let frame = VPXFrame(y: y, u: u, v: v,
                             yStride: Int(raw.yStride), uStride: Int(raw.uStride), vStride: Int(raw.vStride),
                             width: Int(raw.width), height: Int(raw.height),
                             bitDepth: Int(raw.bitDepth), fullRange: raw.fullRange != 0,
                             matrix: Int(raw.matrix), timestampMs: raw.timestampMs)
        do {
            try frameHandler(frame)
        } catch {
            pendingError = error
        }
    }
}

/// C trampoline: libvpx calls this once per decoded picture.
private func vpxFrameCallback(_ opaque: UnsafeMutableRawPointer?, _ frame: UnsafePointer<GVpxFrame>?) {
    guard let opaque, let frame else { return }
    Unmanaged<VPXDecoder>.fromOpaque(opaque).takeUnretainedValue().handle(frame.pointee)
}
