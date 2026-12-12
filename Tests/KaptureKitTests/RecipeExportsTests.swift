import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KaptureKit

@Suite("RecipeExports")
struct RecipeExportsTests {
    private func withStrip(_ body: (RecipeRenderer, StripRecipe) throws -> Void) throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "KaptureTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StripStore(root: root)
        let frames = (0..<4).map { CaptureFrame(index: $0, image: TestImage.asymmetric()) }
        let recipe = try store.save(frames: frames, templateID: BuiltInTemplates.classicStrip.id)
        try body(RecipeRenderer(store: store), recipe)
    }

    /// The values that decide what leaves the app. A change here is a change
    /// to every file a guest takes home, so it is made on purpose.
    @Test("the standard settings are the ones that ship")
    func standardIsPinned() {
        let standard = ExportSettings.standard
        #expect(standard.dpi == 300)
        #expect(standard.gifHeight == 400)
        #expect(standard.gifDelay == 0.6)
        #expect(standard.movieHeight == 1080)
        #expect(standard.movieSecondsPerFrame == 0.8)
        #expect(standard.pdfPhotoDPI == 300)
    }

    @Test("the PNG of a classic strip is 600x1800 and says 300 dpi")
    func pngIsPrintSize() throws {
        try withStrip { renderer, recipe in
            let data = try renderer.pngData(recipe)
            let image = try ImageCodec.decodePNG(data)

            #expect(image.width == 600)
            #expect(image.height == 1800)
            #expect(ImageCodec.dpi(of: data) == 300)
        }
    }

    @Test("the GIF holds every shot at an even size and loops forever")
    func gifHoldsEveryShot() throws {
        try withStrip { renderer, recipe in
            let data = try renderer.gifData(recipe)
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let template = try renderer.template(for: recipe).applying(recipe.style)
            let size = RecipeRenderer.evenSize(
                height: ExportSettings.standard.gifHeight, aspect: template.photoAspect
            )

            #expect(CGImageSourceGetCount(source) == recipe.frameIDs.count)
            for index in 0..<CGImageSourceGetCount(source) {
                let frame = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
                #expect(CGFloat(frame.width) == size.width)
                #expect(CGFloat(frame.height) == size.height)
            }
            let properties = try #require(
                CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
            )
            let gif = try #require(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            #expect(gif[kCGImagePropertyGIFLoopCount] as? Int == 0)
        }
    }

    @Test("the movie frames are 1080 high and even both ways")
    func movieFramesAreEven() throws {
        try withStrip { renderer, recipe in
            let frames = try renderer.movieFrames(recipe)

            #expect(frames.count == recipe.frameIDs.count)
            for frame in frames {
                #expect(frame.height == 1080)
                #expect(frame.width.isMultiple(of: 2))
                #expect(frame.height.isMultiple(of: 2))
            }
        }
    }

    @Test("the clipboard gets the print PNG and a 2x6 inch PDF")
    func clipboardFlavours() throws {
        try withStrip { renderer, recipe in
            let flavours = try renderer.clipboardFlavours(recipe)

            let png = try ImageCodec.decodePNG(flavours.png)
            #expect(png.width == 600 && png.height == 1800)
            #expect(ImageCodec.dpi(of: flavours.png) == 300)
            let provider = try #require(CGDataProvider(data: flavours.pdf as CFData))
            let page = try #require(CGPDFDocument(provider)?.page(at: 1))
            let box = page.getBoxRect(.mediaBox)
            #expect(box.width == 144)
            #expect(box.height == 432)
        }
    }
}
