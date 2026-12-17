import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import KaptureKit

@Suite("MovieRenderer", .timeLimit(.minutes(1)))
struct MovieRendererTests {
    /// Runs `body` against a URL in a directory that is removed afterwards.
    /// `AVAssetWriter` needs a real file, so this is the one suite that cannot
    /// work in memory.
    private func withOutputURL(_ body: (URL) async throws -> Void) async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "KaptureTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory.appending(path: "movie.mp4"))
    }

    private func frames(_ count: Int) -> [CGImage] {
        (0..<count).map { TestImage.solid(width: 320, height: 240, gray: CGFloat($0) / 4) }
    }

    @Test("writing stills produces a playable movie of the expected length")
    func writesMovie() async throws {
        try await withOutputURL { url in
            try await MovieRenderer.writeMP4(frames: frames(4), secondsPerFrame: 0.8, to: url)

            #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
            let duration = try await AVURLAsset(url: url).load(.duration).seconds
            // Within a frame of 4 x 0.8. The tail is `endSession`, which is
            // what stops the last still being a zero-length frame.
            #expect(abs(duration - 3.2) < 0.1)
        }
    }

    @Test("the movie is the size of the frames it was given")
    func matchesFrameSize() async throws {
        try await withOutputURL { url in
            try await MovieRenderer.writeMP4(frames: frames(2), secondsPerFrame: 0.5, to: url)

            let track = try await #require(
                AVURLAsset(url: url).loadTracks(withMediaType: .video).first
            )
            let size = try await track.load(.naturalSize)
            #expect(size == CGSize(width: 320, height: 240))
        }
    }

    private func frameCount(_ url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        // `copyNextSampleBuffer` blocks. On the cooperative pool, which has one
        // thread per core, it froze the whole test run on 3-core CI machines.
        let target = ReadTarget(asset: asset, track: track)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try Self.countSamples(target) })
            }
        }
    }

    /// Carries a loaded asset and its track to the reader's queue. Neither is
    /// `Sendable`; only that queue touches them after the hand-off (ADR-009).
    private struct ReadTarget: @unchecked Sendable {
        let asset: AVURLAsset
        let track: AVAssetTrack
    }

    private static func countSamples(_ target: ReadTarget) throws -> Int {
        let reader = try AVAssetReader(asset: target.asset)
        let output = AVAssetReaderTrackOutput(track: target.track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            count += CMSampleBufferGetNumSamples(sample)
        }
        return count
    }

    @Test("waiting on a failed writer throws at once")
    func waitThrowsOnFailure() async throws {
        let failure = CocoaError(.fileWriteOutOfSpace)
        await #expect(throws: MovieRenderError.writeFailed(failure.localizedDescription)) {
            try await MovieRenderer.waitUntilReady(isReady: { false }, failure: { failure })
        }
    }

    @Test("waiting on a ready writer returns")
    func waitReturnsWhenReady() async throws {
        try await MovieRenderer.waitUntilReady(isReady: { true }, failure: { nil })
    }

    /// `NSSavePanel` hands back whatever the user picked, including a file they
    /// meant to replace, and `AVAssetWriter` refuses a URL that exists.
    @Test("writing over an existing file replaces it")
    func replacesExistingFile() async throws {
        try await withOutputURL { url in
            try Data([0x00, 0x01]).write(to: url)
            try await MovieRenderer.writeMP4(frames: frames(4), secondsPerFrame: 0.5, to: url)

            #expect(try await frameCount(url) == 4)
        }
    }

    @Test("a failed write leaves the file it would have replaced, and no scratch file")
    func failureKeepsOriginal() async throws {
        try await withOutputURL { url in
            let original = Data([0x00, 0x01, 0x02])
            try original.write(to: url)
            let directory = url.deletingLastPathComponent()
            let scratch = directory.appending(path: "scratch", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let manager = FileManager.default
            try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            defer {
                try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            }

            await #expect(throws: (any Error).self) {
                try await MovieRenderer.writeMP4(
                    frames: frames(4), secondsPerFrame: 0.5, to: url, scratch: scratch
                )
            }

            #expect(try Data(contentsOf: url) == original)
            #expect(try manager.contentsOfDirectory(atPath: scratch.path).isEmpty)
        }
    }

    @Test("an odd dimension is refused rather than handed to the encoder")
    func rejectsOddDimensions() async throws {
        try await withOutputURL { url in
            await #expect(throws: MovieRenderError.oddDimensions(width: 321, height: 240)) {
                try await MovieRenderer.writeMP4(
                    frames: [TestImage.solid(width: 321, height: 240)],
                    secondsPerFrame: 0.5,
                    to: url
                )
            }
        }
    }

    @Test("a movie with no frames is refused rather than written empty")
    func rejectsEmpty() async throws {
        try await withOutputURL { url in
            await #expect(throws: MovieRenderError.noFrames) {
                try await MovieRenderer.writeMP4(frames: [], secondsPerFrame: 0.5, to: url)
            }
        }
    }

    /// 32BGRA is one byte-order mistake away from swapping red and blue. Nothing
    /// else in the suite would catch it: size, duration and file are correct either way.
    @Test("the movie keeps red red")
    func preservesChannelOrder() async throws {
        try await withOutputURL { url in
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let context = CGContext(
                data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
            let red = context.makeImage()!

            try await MovieRenderer.writeMP4(frames: [red, red], secondsPerFrame: 0.5, to: url)

            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            let (frame, _) = try await generator.image(at: CMTime(value: 1, timescale: 10))
            let pixels = TestImage.pixels(frame)
            // Lossy, so this asks which channel dominates rather than for 255.
            #expect(pixels[0] > 180)
            #expect(pixels[2] < 80)
        }
    }
}
