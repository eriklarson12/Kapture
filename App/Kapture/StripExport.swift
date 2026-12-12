import AppKit
import KaptureKit
import UniformTypeIdentifiers

/// Every format shares one timestamp, so a strip's PNG, GIF, movie and PDF
/// sort together in a folder. Sizes and rates are `ExportSettings`, in the engine.
enum StripExport {
    /// `scalingFactor` is the one value that must stay at 1. Anything else and
    /// the strip stops being two inches wide, and only a ruler will show it.
    static func printInfo(pageSize: CGSize) -> NSPrintInfo {
        let inherited = NSPrintInfo.shared.dictionary() as? [NSPrintInfo.AttributeKey: Any]
        let info = inherited.map(NSPrintInfo.init(dictionary:)) ?? NSPrintInfo()
        info.paperSize = pageSize
        info.topMargin = 0
        info.bottomMargin = 0
        info.leftMargin = 0
        info.rightMargin = 0
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        info.scalingFactor = 1
        return info
    }

    static func filename(for recipe: StripRecipe, ext: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Kapture-\(formatter.string(from: recipe.createdAt)).\(ext)"
    }
}

extension BoothModel {
    /// The preview render is thrown away rather than upscaled, which is the
    /// whole point of storing a recipe instead of a raster.
    func exportStrip() async {
        await export(
            type: .png,
            ext: "png",
            message: "Export this strip as a \(Int(ExportSettings.standard.dpi)) dpi PNG."
        ) { renderer, recipe in
            try renderer.pngData(recipe)
        }
    }

    /// The shots as a looping GIF. Not the strip: the paper does not animate,
    /// and a face is what people send each other.
    func exportGIF() async {
        await export(
            type: .gif, ext: "gif", message: "Export the shots as a looping GIF."
        ) { renderer, recipe in
            try renderer.gifData(recipe)
        }
    }

    /// A PNG asks to be printed at 2x6 inches through metadata some print paths
    /// ignore; a PDF's page box measures two by six and can't be read any other way.
    func exportPDF() async {
        await export(
            type: .pdf,
            ext: "pdf",
            message: "Export this strip as a PDF that prints at a true 2x6 inches."
        ) { renderer, recipe in
            try renderer.renderPDF(recipe, photoDPI: ExportSettings.standard.pdfPhotoDPI)
        }
    }

    /// The same shots as an MP4, which plays inline on a phone and keeps the
    /// colours a GIF has to throw away.
    func exportMovie() async {
        guard let recipe = strip?.recipe else { return }
        guard let url = await save(
            recipe, type: .mpeg4Movie, ext: "mp4", message: "Export the shots as a movie."
        ) else { return }

        await exporting {
            let renderer = self.renderer
            let frames = try await offMain { try renderer.movieFrames(recipe) }
            try await MovieRenderer.writeMP4(
                frames: frames,
                secondsPerFrame: ExportSettings.standard.movieSecondsPerFrame,
                to: url
            )
        }
    }

    func copyStrip() async {
        guard let recipe = strip?.recipe else { return }
        await exporting {
            let renderer = self.renderer
            let flavours = try await offMain { try renderer.clipboardFlavours(recipe) }

            let pasteboard = NSPasteboard.general
            pasteboard.declareTypes([.png, .pdf], owner: nil)
            pasteboard.setData(flavours.png, forType: .png)
            pasteboard.setData(flavours.pdf, forType: .pdf)
            confirmCopy()
        }
    }

    /// Two strips on a 4x6 sheet, which is the stock a booth prints on: one
    /// sheet, one cut, two keepsakes.
    func printStrip() async {
        guard let recipe = strip?.recipe else { return }
        await exporting {
            let renderer = self.renderer
            let layout = SheetLayout()
            let resolved = try await offMain {
                try renderer.resolve(recipe, photoDPI: ExportSettings.standard.pdfPhotoDPI)
            }

            let operation = NSPrintOperation(
                view: StripPrintView(strip: resolved, layout: layout),
                printInfo: StripExport.printInfo(pageSize: layout.pageSize)
            )
            operation.showsPrintPanel = true
            operation.showsProgressPanel = true
            operation.run()
        }
    }

    /// The one shape a file export takes: ask where, then render and write off
    /// the main actor.
    private func export(
        type: UTType,
        ext: String,
        message: String,
        produce: @escaping @Sendable (RecipeRenderer, StripRecipe) throws -> Data
    ) async {
        guard let recipe = strip?.recipe else { return }
        guard let url = await save(recipe, type: type, ext: ext, message: message) else { return }

        await exporting {
            let renderer = self.renderer
            try await offMain { try produce(renderer, recipe).write(to: url) }
        }
    }

    /// Counted, not flagged: the save panel is not modal, so two exports can
    /// overlap and the first to finish must not re-enable the controls.
    private func exporting(_ work: () async throws -> Void) async {
        exportsInFlight += 1
        defer { exportsInFlight -= 1 }
        do {
            try await work()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func confirmCopy() {
        didCopy = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            didCopy = false
        }
    }

    /// The save panel the exports share, so they cannot drift on naming or on
    /// what a cancel does.
    private func save(
        _ recipe: StripRecipe, type: UTType, ext: String, message: String
    ) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = StripExport.filename(for: recipe, ext: ext)
        panel.message = message
        guard await panel.begin() == .OK else { return nil }
        return panel.url
    }
}
