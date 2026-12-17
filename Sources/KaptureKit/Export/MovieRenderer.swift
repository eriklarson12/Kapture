import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

public enum MovieRenderError: Error, Equatable {
    case noFrames
    /// H.264 encodes in 16x16 macroblocks and will not take an odd width or
    /// height. `RecipeRenderer.evenSize` is what normally prevents this.
    case oddDimensions(width: Int, height: Int)
    case pixelBufferUnavailable
    case writeFailed(String)
}

extension MovieRenderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noFrames:
            "This strip has no photos to make a movie from. Shoot a strip first."
        case .oddDimensions(let width, let height):
            "A movie cannot be \(width)x\(height) pixels, because both sides must be even. "
                + "Pick another template and save again."
        case .pixelBufferUnavailable:
            "There was not enough memory to make the movie. Close other apps and try again."
        case .writeFailed(let detail):
            "The movie could not be written. \(detail) "
                + "Check there is space on the disk and try again."
        }
    }
}

/// Stills out to an H.264 movie. The one engine file allowed to import
/// AVFoundation (ADR-013), and only its writing half — capture stays behind `CameraSource`.
public enum MovieRenderer {
    private static let timescale: CMTimeScale = 600

    /// Writes `frames` to `url` as an MP4, holding each for `secondsPerFrame`.
    /// A URL rather than `Data` because `AVAssetWriter` only writes to a file.
    ///
    /// The movie is written in `scratch` and swapped in once complete, so a
    /// failed export leaves a file already at `url` untouched.
    public static func writeMP4(
        frames: [CGImage],
        secondsPerFrame: Double,
        to url: URL,
        scratch: URL = FileManager.default.temporaryDirectory
    ) async throws {
        guard let first = frames.first else { throw MovieRenderError.noFrames }
        let width = first.width
        let height = first.height
        guard width % 2 == 0, height % 2 == 0 else {
            throw MovieRenderError.oddDimensions(width: width, height: height)
        }

        let temp = scratch.appending(path: "\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: temp) }
        try await write(
            frames, width: width, height: height, secondsPerFrame: secondsPerFrame, to: temp
        )
        // `AVAssetWriter` refuses a URL that exists, and `NSSavePanel` hands
        // back a file the user may have picked to overwrite.
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
    }

    /// Returns as soon as `isReady()`, and throws as soon as `failure()` is
    /// non-nil. A failed writer never becomes ready again, so polling the flag
    /// alone waits forever.
    static func waitUntilReady(
        isReady: () -> Bool, failure: () -> Error?
    ) async throws {
        while true {
            if let error = failure() {
                throw MovieRenderError.writeFailed(error.localizedDescription)
            }
            if isReady() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func write(
        _ frames: [CGImage], width: Int, height: Int, secondsPerFrame: Double, to url: URL
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height
            ]
        )
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)

        guard writer.startWriting() else {
            throw MovieRenderError.writeFailed(message(for: writer))
        }
        writer.startSession(atSourceTime: .zero)

        do {
            for (index, frame) in frames.enumerated() {
                // Appending while the input is not ready is dropped rather than
                // reported, which produces a short movie and no error anywhere.
                try await waitUntilReady(
                    isReady: { input.isReadyForMoreMediaData },
                    failure: {
                        writer.status == .failed
                            ? writer.error ?? CocoaError(.fileWriteUnknown) : nil
                    }
                )
                let buffer = try pixelBuffer(
                    for: frame, from: adaptor, width: width, height: height
                )
                guard adaptor.append(
                    buffer, withPresentationTime: time(Double(index) * secondsPerFrame)
                ) else { throw MovieRenderError.writeFailed(message(for: writer)) }
            }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }

        input.markAsFinished()
        // Ends past the last frame, so the final still has a duration instead
        // of being a zero-length tail the player skips.
        writer.endSession(atSourceTime: time(Double(frames.count) * secondsPerFrame))
        await writer.finishWriting()

        guard writer.status == .completed else {
            throw MovieRenderError.writeFailed(message(for: writer))
        }
    }

    private static func time(_ seconds: Double) -> CMTime {
        CMTime(value: Int64((seconds * Double(timescale)).rounded()), timescale: timescale)
    }

    private static func message(for writer: AVAssetWriter) -> String {
        writer.error?.localizedDescription ?? "status \(writer.status.rawValue)"
    }

    /// `noneSkipFirst` with `byteOrder32Little` is what 32BGRA means to
    /// CoreGraphics. Getting it wrong swaps red and blue.
    private static func pixelBuffer(
        for image: CGImage,
        from adaptor: AVAssetWriterInputPixelBufferAdaptor,
        width: Int,
        height: Int
    ) throws -> CVPixelBuffer {
        guard let pool = adaptor.pixelBufferPool else {
            throw MovieRenderError.pixelBufferUnavailable
        }
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created) == kCVReturnSuccess,
              let buffer = created else {
            throw MovieRenderError.pixelBufferUnavailable
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: base,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { throw MovieRenderError.pixelBufferUnavailable }

        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}
