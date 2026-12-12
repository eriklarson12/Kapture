import CoreGraphics
import Foundation

/// Each export as one call, so the save panel, the clipboard and the share
/// server cannot render the same format three different ways.
extension RecipeRenderer {
    /// Re-rendered at print scale, never the preview upscaled.
    public func pngData(_ recipe: StripRecipe, settings: ExportSettings = .standard) throws -> Data {
        let scale = try template(for: recipe).scale(forDPI: settings.dpi)
        return try ImageCodec.encodePNG(render(recipe, scale: scale), dpi: settings.dpi)
    }

    /// The shots, not the strip: the paper does not animate.
    public func gifData(_ recipe: StripRecipe, settings: ExportSettings = .standard) throws -> Data {
        let frames = try renderFrames(recipe, height: settings.gifHeight)
        return try ImageCodec.encodeGIF(frames, delaySeconds: settings.gifDelay)
    }

    /// Frames only: `MovieRenderer` writes to a URL, which the caller owns.
    public func movieFrames(
        _ recipe: StripRecipe, settings: ExportSettings = .standard
    ) throws -> [CGImage] {
        try renderFrames(recipe, height: settings.movieHeight)
    }

    /// PNG first because a consumer takes the first flavour it understands and
    /// a strip is a photograph; the PDF is for anything that asks to scale.
    public func clipboardFlavours(
        _ recipe: StripRecipe, settings: ExportSettings = .standard
    ) throws -> (png: Data, pdf: Data) {
        (
            png: try pngData(recipe, settings: settings),
            pdf: try renderPDF(recipe, photoDPI: settings.pdfPhotoDPI)
        )
    }
}
