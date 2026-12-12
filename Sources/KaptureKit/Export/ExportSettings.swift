import CoreGraphics

/// Every number that decides what an export is, in the engine so a test pins
/// what ships.
public struct ExportSettings: Equatable, Sendable {
    /// Print resolution. The classic strip at 300 dpi is 600x1800 pixels,
    /// which is a true 2x6 inches.
    public var dpi: CGFloat

    /// Small enough to send. A GIF is 256 colours whatever size it is, so
    /// spending pixels on it buys file size and not much else.
    public var gifHeight: CGFloat
    public var gifDelay: Double

    /// The frames arrive 1080 tall, so this is the largest size that never
    /// upscales.
    public var movieHeight: CGFloat
    public var movieSecondsPerFrame: Double

    /// Higher buys nothing a printer can use: a real four-shot strip is 12.6 MB
    /// with the stored frames embedded and 2.1 MB at 300 dpi.
    public var pdfPhotoDPI: CGFloat

    public init(
        dpi: CGFloat,
        gifHeight: CGFloat,
        gifDelay: Double,
        movieHeight: CGFloat,
        movieSecondsPerFrame: Double,
        pdfPhotoDPI: CGFloat
    ) {
        self.dpi = dpi
        self.gifHeight = gifHeight
        self.gifDelay = gifDelay
        self.movieHeight = movieHeight
        self.movieSecondsPerFrame = movieSecondsPerFrame
        self.pdfPhotoDPI = pdfPhotoDPI
    }

    public static let standard = ExportSettings(
        dpi: 300,
        gifHeight: 400,
        gifDelay: 0.6,
        movieHeight: 1080,
        movieSecondsPerFrame: 0.8,
        pdfPhotoDPI: 300
    )
}
