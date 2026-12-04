import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import GifTrimCore

/// WebM (VP8/VP9) support: AVFoundation cannot open the container, so GifTrim decodes it with
/// libvpx into a temporary H.264 movie. These tests use small checked-in fixtures generated from
/// synthetic frames (red square, white marker, blue background) at 320x180, 30 fps, 2 seconds.
@Suite struct WebMTests {
    static func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: "webm",
                                       subdirectory: "Fixtures"))
    }

    static func isRed(_ c: (r: Int, g: Int, b: Int)) -> Bool {
        c.r > 230 && c.g < 30 && c.b < 30
    }

    static func isBlue(_ c: (r: Int, g: Int, b: Int)) -> Bool {
        c.b > 230 && c.r < 30 && c.g < 30
    }

    @Test func webMIsOfferedByTheOpenPanel() {
        #expect(MediaSource.videoTypes.contains { $0.identifier == "org.webmproject.webm" })
        #expect(MediaSource.requiresDecoding(URL(fileURLWithPath: "/tmp/x.webm")))
    }

    @Test func metadataIsReadWithoutDecoding() async throws {
        let url = try Self.fixture("test-vp8")
        let source = try await MediaSource.open(urls: [url], prepareVideo: false)
        #expect(source.kind == .video)
        #expect(source.isWebM)
        #expect(!source.isDiscrete)
        #expect(source.asset == nil)
        #expect(source.size == CGSize(width: 320, height: 180))
        #expect(abs(source.duration - 2) < 0.1)
        #expect(abs(source.nominalFrameRate - 30) < 1)
        // No frame decoding happened, so there is no temporary movie to leak.
        #expect(source.playbackURL == url)
    }

    @Test func vp8DecodesToFramesWithCorrectColors() async throws {
        let url = try Self.fixture("test-vp8")
        let source = try await MediaSource.open(urls: [url])
        #expect(source.isWebM)
        #expect(source.playbackURL != url)
        #expect(FileManager.default.fileExists(atPath: source.playbackURL.path))
        #expect(abs(source.duration - 2) < 0.1)

        let frame = try await source.image(at: 0.5)
        #expect(frame.width == 320 && frame.height == 180)
        #expect(Self.isRed(Fixtures.pixel(frame, x: 10, y: 10)))
        #expect(Self.isBlue(Fixtures.pixel(frame, x: 200, y: 150)))
        #expect(Self.isBlue(Fixtures.pixel(frame, x: 300, y: 170)))
    }

    @Test func vp9DecodesAndProducesThumbnails() async throws {
        let url = try Self.fixture("test-vp9")
        let source = try await MediaSource.open(urls: [url])
        let thumbs = await source.thumbnails(count: 5, maxDimension: 80)
        #expect(thumbs.count == 5)
        #expect(thumbs.allSatisfy { $0.width <= 80 && $0.height <= 80 })
    }

    @Test func webMFramesExportToGIF() async throws {
        let url = try Self.fixture("test-vp9")
        let source = try await MediaSource.open(urls: [url])
        var project = Project(sourceURL: url, trimStart: 0, trimEnd: 1)
        project.settings.fps = 10
        project.settings.width = 160
        let output = Fixtures.tempGIF()
        defer { try? FileManager.default.removeItem(at: output) }

        let result = try await Exporter.export(project: project, source: source, to: output)
        #expect(result.frameCount == 10)
        #expect(result.size == CGSize(width: 160, height: 90))
        let info = Fixtures.inspect(output)
        #expect(info.count == 10)
        #expect(info.size == CGSize(width: 160, height: 90))
        let first = try #require(info.first)
        #expect(Self.isRed(Fixtures.pixel(first, x: 5, y: 5)))
        #expect(Self.isBlue(Fixtures.pixel(first, x: 110, y: 80)))
    }

    @Test func unknownSizeSegmentAndClusterAreSupported() async throws {
        // Streamed/live WebM (and Chrome MediaRecorder output) uses "unknown size" markers.
        let url = try Self.fixture("test-unknown-size")
        let meta = try await MediaSource.open(urls: [url], prepareVideo: false)
        #expect(meta.size == CGSize(width: 320, height: 180))
        #expect(abs(meta.duration - 2) < 0.1)
        let source = try await MediaSource.open(urls: [url])
        let frame = try await source.image(at: 0.5)
        #expect(Self.isRed(Fixtures.pixel(frame, x: 10, y: 10)))
    }

    @Test func temporaryMovieIsDeletedWithTheSource() async throws {
        let url = try Self.fixture("test-vp8")
        var source: MediaSource? = try await MediaSource.open(urls: [url])
        let proxy = try #require(source?.playbackURL)
        #expect(FileManager.default.fileExists(atPath: proxy.path))
        source = nil
        #expect(!FileManager.default.fileExists(atPath: proxy.path))
    }

    @Test func av1WebMReportsTheUnsupportedCodec() async throws {
        var data = try Data(contentsOf: try Self.fixture("test-vp8"))
        let codec = Data("V_VP8".utf8)
        if let range = data.range(of: codec) {
            data.replaceSubrange(range, with: Data("V_AV1".utf8))
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("giftrim-av1-\(UUID().uuidString).webm")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try await MediaSource.open(urls: [url])
            Issue.record("AV1 should not be accepted")
        } catch let error as GifTrimError {
            if case .unsupportedCodec(let name) = error {
                #expect(name == "AV1")
            } else {
                Issue.record("unexpected error: \(error)")
            }
        }
    }
}
