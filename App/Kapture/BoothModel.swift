import CoreGraphics
import Foundation
import KaptureKit
import Observation

/// One finished strip, held as both the stored recipe and the image rendered
/// from it. The recipe is the truth; the image is a view of it at one scale.
struct RenderedStrip: Identifiable {
    var recipe: StripRecipe
    var image: CGImage
    var id: UUID { recipe.id }
}

enum CameraStatus: Equatable {
    case starting
    case live
    case failed(String)
}

/// App state: the camera, the run in progress, and the strip that came out of
/// it. All the policy lives here so the views stay declarative.
@MainActor
@Observable
final class BoothModel {
    #if DEBUG
    let camera: any CameraSource = DemoMode.root.map {
        DemoCamera(directory: $0.appending(path: "Photos", directoryHint: .isDirectory))
    } ?? AVFoundationCamera()
    #else
    let camera = AVFoundationCamera()
    #endif
    /// Built before the runner, because the runner is handed it.
    let sounds = BoothSounds()
    let store: StripStore
    let templateStore: TemplateStore
    let runner: CaptureRunner
    /// The hold between two strips in a queue. Lives here because the key handling,
    /// the hint line and the inspector all read it.
    let restart = RestartTimer()

    /// Held rather than read on demand, because every preview render asks for a
    /// template and reading files to answer would be absurd.
    private(set) var userTemplates: [StripTemplate] = []

    private(set) var cameraStatus: CameraStatus = .starting
    /// The strip on screen, if any. Every edit, retake and refresh goes through it.
    private(set) var session: StripSession?
    private(set) var isBuilding = false
    /// So the viewport shows the camera rather than the strip while retaking.
    private(set) var retakingFrame: Int?
    /// Written by `StripExport.swift`. A count, so overlapping exports keep
    /// the controls disabled until the last one ends.
    var exportsInFlight = 0
    var isExporting: Bool { exportsInFlight > 0 }
    /// A copy leaves no panel and no file, so the menu item says it happened
    /// for a moment. Nothing else would.
    var didCopy = false
    var errorMessage: String?
    /// Separate from `errorMessage`, which is titled as a failure and would be
    /// the wrong frame for "Added a template".
    var notice: String?
    /// The template the editor is open on, if it is open. Nil dismisses it.
    var editingTemplate: TemplateEdit?
    /// Lives here because the View menu, layout and key handling all read it.
    /// Leaving kiosk stops the queue too, so it can't restart behind an open inspector.
    var isKiosk = false {
        didSet { if !isKiosk { stopQueue() } }
    }

    /// Off by default and kiosk-only: anywhere else this is a timer that throws
    /// away the strip somebody is working on.
    var autoRestart = false

    /// So a party is captioned once rather than once per run. Each strip still
    /// stores its own text; this is what a new one starts from.
    var standingCaption = ""

    /// A picture is held as well as named because an asset id belongs to one
    /// strip's package (ADR-012); the image is what gets copied into each new one.
    var standingBackdrop: StripBackground?
    @ObservationIgnored var standingBackdropImage: CGImage?

    /// On for strips shot from now; a strip already on disk has no such key
    /// and stays centred (ADR-025). Standing, like the backdrop.
    var standingFaceFraming = true

    /// Never on at launch: serving photographs to a network nobody asked to join
    /// isn't a default anyone would choose. Written by `StripSharing.swift`.
    var isSharing = false
    var shareURL: URL?
    var shareQR: CGImage?
    /// A server that will not start is text on screen, never a switch that
    /// silently does nothing.
    var shareError: String?

    @ObservationIgnored var server: StripServer?
    /// One render per asset for the shared strip, however many phones ask.
    @ObservationIgnored var shareCache: ShareRenderCache?
    @ObservationIgnored var sharePort: UInt16?
    @ObservationIgnored var shareToken: ShareToken?
    @ObservationIgnored var sharedRecipe: UUID?

    /// The running queue, held so anything can stop it.
    @ObservationIgnored private var queue: Task<Void, Never>?
    /// Clears what a crash mid-save left behind. Held so the first save waits
    /// for it rather than racing it.
    @ObservationIgnored private var sweep: Task<Void, Never>?

    /// The template owns the shot count; a sequence with its own independent
    /// count is how a three-shot run ends up rendered into a four-frame strip.
    var templateID = BuiltInTemplates.classicStrip.id {
        didSet { sequence.frameCount = template.frameCount }
    }

    var sequence = CaptureSequence.standard {
        didSet { runner.sequence = sequence }
    }

    /// The one lookup every render path takes; a strip shot with an imported
    /// template renders only because this is what reaches `RecipeRenderer` (ADR-014).
    var templates: [String: StripTemplate] {
        TemplateStore.catalogue(with: userTemplates)
    }

    /// Built-ins first, in their own order, then the user's by name. The
    /// shipped three stay where they have always been in the picker.
    var allTemplates: [StripTemplate] {
        BuiltInTemplates.all + userTemplates
    }

    /// The one renderer the app builds; every export path used to construct its own
    /// with the built-ins only, a bug an imported template found on the next launch.
    var renderer: RecipeRenderer {
        RecipeRenderer(store: store, templates: templates, masks: masks, faces: faces)
    }

    /// One set of person masks for the whole app: every export path goes through
    /// `renderer`, so all outputs share it and a frame is segmented once.
    @ObservationIgnored private let masks = PersonMaskStore()
    /// Faces found once per frame, for the same reason.
    @ObservationIgnored private let faces = FaceStore()

    /// The intended recipe beside the last image that rendered. Nil until the
    /// first render lands.
    var strip: RenderedStrip? {
        guard let session, let image = session.image else { return nil }
        return RenderedStrip(recipe: session.recipe, image: image)
    }

    /// Templates are addressed by id so the picker selects one rather than
    /// editing the selected one's identity.
    var template: StripTemplate {
        templates[templateID] ?? BuiltInTemplates.classicStrip
    }

    /// The base template with this strip's overrides applied, so an untouched
    /// inspector control shows what the template gives rather than blank.
    var shownTemplate: StripTemplate {
        let base = templates[strip?.recipe.templateID ?? templateID]
            ?? BuiltInTemplates.classicStrip
        return base.applying(strip?.recipe.style)
    }

    /// A four-frame strip cannot be re-rendered into a three-frame template, so
    /// while one is shown the picker offers only templates that can hold it.
    var availableTemplates: [StripTemplate] {
        guard let strip else { return allTemplates }
        return allTemplates.filter { $0.frameCount == strip.recipe.frameIDs.count }
    }

    var isRunning: Bool {
        switch runner.state {
        case .idle, .finished, .failed: false
        default: true
        }
    }

    /// True while a finished strip is being held before the next run starts.
    var isHolding: Bool {
        restart.secondsRemaining != nil
    }

    var canCapture: Bool {
        cameraStatus == .live && !isRunning && !isBuilding && !isExporting
            && retakingFrame == nil
    }

    init(root: URL = .kaptureSupportDirectory) {
        self.store = StripStore(root: root)
        self.templateStore = TemplateStore(root: root)
        self.runner = CaptureRunner(camera: camera, sequence: .standard, cues: sounds)
        loadTemplates()
        self.sequence.frameCount = template.frameCount
        let store = self.store
        sweep = Task.detached(priority: .utility) { try? store.sweepStaging() }
    }

    /// A file that does not import is left out and named, so every strip
    /// using it fails with its real fault on screen rather than as an unknown template.
    private func loadTemplates() {
        let listing = templateStore.listing()
        userTemplates = listing.items
        guard !listing.skipped.isEmpty else { return }
        notice = (listing.skipped.count == 1
            ? "A template file was left out."
            : "\(listing.skipped.count) template files were left out.")
            + listing.skipped.map {
                "\n\u{201C}\($0.url.lastPathComponent)\u{201D}: \($0.reason)"
            }.joined()
    }

    /// Shows a line about something that worked, and takes it away again. A
    /// report with no dismissal would sit over the viewport until the next one.
    func report(_ message: String) {
        notice = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            if notice == message { notice = nil }
        }
    }

    /// The catalogue is derived from these, so this is the only thing that
    /// has to be refreshed after a save, import or removal.
    func reloadTemplates() {
        loadTemplates()
        // The shared recipe is unchanged, but what it draws may not be.
        shareCache?.invalidate()
    }

    func startCamera() async {
        do {
            try await camera.start()
            cameraStatus = .live
        } catch {
            cameraStatus = .failed(error.localizedDescription)
        }
    }

    /// A stopped session is never shown as live, or the shutter stays enabled
    /// and the run fails with "The camera is not running."
    func stopCamera() {
        camera.stop()
        cameraStatus = .starting
    }

    /// Runs the sequence, stores the frames, and renders the strip.
    func capture() async {
        session = nil
        errorMessage = nil
        runner.reset()

        await runner.run()

        if case .failed(let message) = runner.state {
            errorMessage = message
            return
        }
        guard runner.isComplete else { return }
        await buildStrip()
    }

    /// Called during a hold, this cancels that hold and shoots now, so one key
    /// covers both cases. Without auto-restart it runs exactly once.
    func startQueue() {
        queue?.cancel()
        restart.stop()
        queue = Task { [weak self] in await self?.runQueue() }
    }

    func stopQueue() {
        queue?.cancel()
        queue = nil
        restart.stop()
        runner.cancel()
    }

    private func runQueue() async {
        repeat {
            await capture()
            // A failure ends the queue: counting down into a failed camera would
            // just redraw the same error forever, with no gap to fix it.
            guard isKiosk, autoRestart, strip != nil, errorMessage == nil,
                  !Task.isCancelled else { return }
        } while await restart.wait() == .fired
    }

    /// One field, two effects: it captions the strip on screen and every strip
    /// shot after it.
    func setCaption(_ text: String) {
        standingCaption = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard strip != nil else { return }
        Task { await restyle { $0.caption = trimmed.isEmpty ? nil : text } }
    }

    /// One field, two effects, like the caption: it changes the strip on screen
    /// and every strip shot after it.
    func setBackdrop(_ backdrop: StripBackground?) async {
        standingBackdrop = backdrop
        // Dropped whenever the backdrop stops being a picture, so the held
        // image and the recorded one cannot describe different things.
        if case .image = backdrop {} else { standingBackdropImage = nil }
        guard strip != nil else { return }
        await restyle { $0.backdrop = backdrop }
    }

    /// Standing, like the backdrop: the strip on screen and every one after it.
    func setFaceFraming(_ on: Bool) async {
        standingFaceFraming = on
        guard strip != nil else { return }
        await restyle { $0.faceFraming = on }
    }

    /// Fitted to the photo band, not the canvas — unlike `setBackgroundImage`,
    /// a backdrop composites inside one photograph, not across the paper.
    func setBackdropImage(_ image: CGImage) async {
        guard let session else { return }
        let size = photoPixelSize
        do {
            let (fitted, assetID) = try await session.edit(
                writing: { store, id in try Self.savePicture(image, covering: size, in: id, store) }
            ) { recipe, written in
                recipe.backdrop = .image(id: written.id)
            }
            standingBackdrop = .image(id: assetID)
            standingBackdropImage = fitted
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The pixels one photograph occupies on a 300 dpi print. The same size
    /// `RecipeRenderer` shrinks a frame to for a PDF.
    private var photoPixelSize: CGSize {
        let template = shownTemplate
        let scale = template.scale(forDPI: ExportSettings.standard.dpi)
        return CGSize(width: template.photoWidth * scale, height: template.photoHeight * scale)
    }

    func retake() {
        session = nil
        retakingFrame = nil
        runner.reset()
    }

    /// Picks the template for the next run, and re-renders the shown strip into
    /// it when there is one.
    func selectTemplate(_ id: String) async {
        templateID = id
        guard strip != nil else { return }
        await restyle { $0.templateID = id }
    }

    /// The one path from an edited recipe to a visible, saved strip. The
    /// session applies the edit before it renders, so overlapping edits stack.
    func restyle(_ mutate: (inout StripRecipe) -> Void) async {
        guard let session else { return }
        do {
            try await session.edit(mutate)
        } catch {
            // The previously shown strip stays up; blanking on a failed edit
            // would lose work that is still on disk.
            errorMessage = error.localizedDescription
        }
    }

    /// The session swaps the frame against its intended recipe, so an edit
    /// made during the countdown survives the retake.
    func retakeFrame(_ index: Int) async {
        guard let session, retakingFrame == nil else { return }
        errorMessage = nil
        retakingFrame = index
        defer { retakingFrame = nil }

        guard let frame = await runner.captureOne(frame: index) else {
            if case .failed(let message) = runner.state { errorMessage = message }
            return
        }
        // Dismissed during the countdown: the shot belongs to no strip.
        guard self.session === session else { return }
        do {
            try await session.replaceFrame(frame.image, at: index)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Copied rather than referenced (ADR-012), so moving or deleting the
    /// original cannot break a strip that already exists.
    func setBackgroundImage(_ image: CGImage) async {
        guard let session else { return }
        let size = shownTemplate.pixelSize(atDPI: ExportSettings.standard.dpi)
        do {
            try await session.edit(
                writing: { store, id in try Self.savePicture(image, covering: size, in: id, store) }
            ) { recipe, written in
                var style = recipe.style ?? StripStyle()
                style.background = .image(id: written.id)
                recipe.style = style
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// A template edit changes what a recipe *means*, not what it says, so
    /// `restyle` sees no difference. Disk is already correct unless this
    /// supersedes an edit that never got written, which the session then writes.
    func refreshStrip() async {
        guard let session else { return }
        do {
            try await session.refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func buildStrip() async {
        isBuilding = true
        defer { isBuilding = false }
        await sweep?.value
        do {
            let trimmed = standingCaption.trimmingCharacters(in: .whitespacesAndNewlines)
            let store = self.store
            let frames = runner.frames
            let templateID = self.templateID
            let caption = trimmed.isEmpty ? nil : standingCaption
            // Attached afterwards, once there is a package to copy it into —
            // writing the standing id here would name an asset from a different strip.
            let backdrop = standingBackdropImage == nil ? standingBackdrop : nil
            let faceFraming = standingFaceFraming
            var recipe = try await offMain {
                try store.save(
                    frames: frames,
                    templateID: templateID,
                    caption: caption,
                    backdrop: backdrop,
                    faceFraming: faceFraming
                )
            }
            recipe = try await carryBackdropPicture(onto: recipe)
            let image = try await renderPreview(recipe)
            session = StripSession(recipe: recipe, image: image, store: store) { [weak self] recipe in
                guard let self else { throw CancellationError() }
                return try await self.renderPreview(recipe)
            }
            // Withdrawn here, not when the run started, so a guest scanning at
            // the end of a hold keeps the whole next run to finish.
            share(recipe)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The standing backdrop's id names an asset inside the strip it was chosen
    /// on, so every strip needs its own copy to stay a self-contained folder (ADR-011, ADR-012).
    private func carryBackdropPicture(onto recipe: StripRecipe) async throws -> StripRecipe {
        guard case .image = standingBackdrop, let picture = standingBackdropImage else {
            return recipe
        }
        let store = self.store
        return try await offMain {
            var copied = recipe
            copied.backdrop = .image(id: try store.saveAsset(picture, in: recipe.id))
            try store.update(copied)
            return copied
        }
    }

    /// Shrinks a chosen picture and copies it into one strip's package. The
    /// session runs it off the main actor.
    nonisolated private static func savePicture(
        _ image: CGImage, covering size: CGSize, in id: UUID, _ store: StripStore
    ) throws -> (image: CGImage, id: UUID) {
        let fitted = StripRenderer.downscaled(image, covering: size)
        return (fitted, try store.saveAsset(fitted, in: id))
    }

    /// Compositing a 600x1800 canvas is not main-thread work, so the render
    /// happens off the actor and only the finished image comes back.
    private func render(_ recipe: StripRecipe, scale: CGFloat) async throws -> CGImage {
        let renderer = self.renderer
        return try await offMain { try renderer.render(recipe, scale: scale) }
    }

    /// The one hop off the main actor for disk and image work: PNG encoding a
    /// 1920x1080 frame, or decoding every recipe in the library, stalls the UI
    /// (docs/conventions.md, Concurrency).
    func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try work() }.value
    }

    private func renderPreview(_ recipe: StripRecipe) async throws -> CGImage {
        try await render(recipe, scale: Self.previewScale)
    }

    /// Enough resolution for a Retina display without paying for a print.
    private static let previewScale: CGFloat = 3
}

extension URL {
    /// Under the sandbox this resolves inside the app's own container.
    static var kaptureSupportDirectory: URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        return base.appending(path: "Kapture", directoryHint: .isDirectory)
    }
}
