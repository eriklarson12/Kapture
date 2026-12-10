import CoreGraphics
import Foundation
import Testing
@testable import KaptureKit

/// Every engine error reaches a person through `localizedDescription`. Without
/// `LocalizedError` that reads "The operation couldn’t be completed. (KaptureKit.… error 1.)".
@Suite("Error messages")
struct ErrorMessageTests {
    private static func expectReadable(_ error: any Error) {
        let described = (error as? any LocalizedError)?.errorDescription
        #expect(described != nil)
        #expect(described?.isEmpty == false)
        for text in [described ?? "", error.localizedDescription] {
            #expect(!text.contains("KaptureKit"))
            #expect(!text.contains("couldn\u{2019}t be completed"))
            #expect(!text.contains("couldn't be completed"))
        }
    }

    @Test(arguments: [
        StripStoreError.notFound(UUID()),
        .missingFrame(UUID()),
        .frameIndexOutOfRange(5),
        .missingAsset(UUID()),
        .unreadableRecipe("It has no \"templateID\"."),
    ])
    func stripStore(_ error: StripStoreError) { Self.expectReadable(error) }

    @Test(arguments: [RecipeRenderError.unknownTemplate("user-x")])
    func recipeRender(_ error: RecipeRenderError) { Self.expectReadable(error) }

    @Test(arguments: [
        StripRenderError.invalidTemplate,
        .frameCountMismatch(expected: 3, actual: 4),
        .contextCreationFailed,
        .missingBackgroundImage(UUID()),
    ])
    func stripRender(_ error: StripRenderError) { Self.expectReadable(error) }

    @Test(arguments: [ImageCodecError.encodeFailed, .decodeFailed])
    func imageCodec(_ error: ImageCodecError) { Self.expectReadable(error) }

    @Test(arguments: [
        MovieRenderError.noFrames,
        .oddDimensions(width: 555, height: 400),
        .pixelBufferUnavailable,
        .writeFailed("The disk is full."),
    ])
    func movieRender(_ error: MovieRenderError) { Self.expectReadable(error) }

    @Test(arguments: [PDFRenderError.contextCreationFailed, .emptySheet])
    func pdfRender(_ error: PDFRenderError) { Self.expectReadable(error) }

    @Test(arguments: [StripServerError.startFailed("Address in use."), .noPort])
    func stripServer(_ error: StripServerError) { Self.expectReadable(error) }

    @Test(arguments: [TemplateStoreError.notFound("user-x")])
    func templateStore(_ error: TemplateStoreError) { Self.expectReadable(error) }

    @Test(arguments: [QRCodeError.generatorUnavailable, .encodingFailed])
    func qrCode(_ error: QRCodeError) { Self.expectReadable(error) }

    @Test(arguments: [
        TemplateImportError.unreadable("It has no \"name\"."),
        .invalidID("a b"),
        .reservedID("classic-strip"),
        .missingName,
        .frameCount(0),
        .columns(3),
        .canvasSize(CGSize(width: 0, height: 0)),
        .negativeMetric("gutter"),
        .captionFontSize(99),
        .imageBackground,
        .noRoomForPhotos,
        .shotCountLocked(id: "user-x", stripsInUse: 2),
    ])
    func templateImport(_ error: TemplateImportError) { Self.expectReadable(error) }

    @Test(arguments: [
        CaptureError.permissionDenied,
        .noDeviceAvailable,
        .sessionNotRunning,
        .captureFailed("The camera was unplugged."),
    ])
    func capture(_ error: CaptureError) { Self.expectReadable(error) }

    /// The failure ADR-014 names: a template file deleted in Finder.
    @Test("a missing template names its id")
    func unknownTemplateNamesID() {
        let message = RecipeRenderError.unknownTemplate("user-x").localizedDescription
        #expect(message.contains("user-x"))
    }

    @Test("a recipe.json missing templateID fails load naming the field")
    func unreadableRecipeNamesField() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "KaptureTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StripStore(root: root)
        let recipe = try store.save(
            frames: [CaptureFrame(index: 0, image: TestImage.solid(width: 8, height: 8))],
            templateID: "classic-strip"
        )
        let url = store.packageURL(for: recipe.id).appending(path: "recipe.json")
        var json = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        json["templateID"] = nil
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let error = #expect(throws: StripStoreError.self) { try store.load(id: recipe.id) }
        let message = error?.localizedDescription ?? ""
        #expect(message.contains("templateID"))
        Self.expectReadable(error ?? .notFound(recipe.id))
    }
}
