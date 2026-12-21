import CoreGraphics
import Foundation

public enum StripStoreError: Error, Equatable {
    case notFound(UUID)
    case missingFrame(UUID)
    case frameIndexOutOfRange(Int)
    case missingAsset(UUID)
    /// `recipe.json` is there but does not decode. Carries the field that failed.
    case unreadableRecipe(String)
}

extension StripStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound:
            "This strip is no longer in the library. Shoot a new one."
        case .missingFrame:
            "A photo in this strip is missing from its folder. Redo that shot."
        case .frameIndexOutOfRange(let index):
            "This strip has no shot \(index + 1). Redo one of the shots it holds."
        case .missingAsset:
            "The picture behind this strip is missing. Choose it again."
        case .unreadableRecipe(let detail):
            "This strip's settings file cannot be read. \(detail) "
                + "Restore the strip's folder from a backup."
        }
    }
}

/// Strips on disk. One strip is one package directory holding its recipe and
/// frames (ADR-011), so deleting a strip is a single filesystem operation.
///
/// ```
/// <root>/Strips/<recipe-uuid>.kapturestrip/
///     recipe.json
///     frames/<frame-uuid>.png
///     assets/<asset-uuid>.png
/// ```
///
/// `assets/` holds pictures the strip refers to but did not shoot (a
/// background image, ADR-012) — same lifetime as the strip, never shared.
/// `root` is injected: the app passes Application Support, tests a temp directory.
public struct StripStore: Sendable {
    public static let packageExtension = "kapturestrip"
    static let stagingPrefix = ".staging-"

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var stripsURL: URL {
        root.appending(path: "Strips", directoryHint: .isDirectory)
    }

    public func packageURL(for id: UUID) -> URL {
        stripsURL.appending(
            path: "\(id.uuidString).\(Self.packageExtension)",
            directoryHint: .isDirectory
        )
    }

    /// Writes the frames and a recipe describing them, and returns that recipe.
    /// Frames are stored in `index` order, matching `photoRects()`.
    @discardableResult
    public func save(
        frames: [CaptureFrame],
        templateID: String,
        filter: PhotoFilter = .none,
        caption: String? = nil,
        style: StripStyle? = nil,
        mirrorOutput: Bool = true,
        backdrop: StripBackground? = nil,
        faceFraming: Bool? = nil
    ) throws -> StripRecipe {
        let ordered = frames.sorted { $0.index < $1.index }
        let recipe = StripRecipe(
            templateID: templateID,
            frameIDs: ordered.map(\.id),
            filter: filter,
            caption: caption,
            style: style,
            mirrorOutput: mirrorOutput,
            backdrop: backdrop,
            faceFraming: faceFraming
        )

        let manager = FileManager.default
        try manager.createDirectory(at: stripsURL, withIntermediateDirectories: true)

        // Built aside and moved into place, so a crash mid-write can't leave a
        // half-written package; the dot-prefixed name also stays invisible to `listRecipes()`.
        let staging = stripsURL.appending(
            path: "\(Self.stagingPrefix)\(recipe.id.uuidString)", directoryHint: .isDirectory
        )
        try manager.createDirectory(
            at: staging.appending(path: "frames", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        defer { try? manager.removeItem(at: staging) }

        for frame in ordered {
            let data = try ImageCodec.encodePNG(frame.image)
            try data.write(to: staging.appending(path: "frames/\(frame.id.uuidString).png"))
        }
        try RecipeCoding.encoder()
            .encode(recipe)
            .write(to: staging.appending(path: "recipe.json"))

        try manager.moveItem(at: staging, to: packageURL(for: recipe.id))
        return recipe
    }

    /// Rewrites a package's recipe in place, leaving the frames alone. A single
    /// small file needs no staging directory; `.atomic` already writes aside and renames.
    public func update(_ recipe: StripRecipe) throws {
        let package = packageURL(for: recipe.id)
        guard FileManager.default.fileExists(atPath: package.path(percentEncoded: false)) else {
            throw StripStoreError.notFound(recipe.id)
        }
        try RecipeCoding.encoder()
            .encode(recipe)
            .write(to: package.appending(path: "recipe.json"), options: .atomic)
    }

    /// Swaps one frame and returns the recipe that names it. Order matters:
    /// write new frame, then recipe, then delete old — an early delete risks an unrenderable strip.
    public func replaceFrame(
        _ image: CGImage, at index: Int, in recipe: StripRecipe
    ) throws -> StripRecipe {
        guard recipe.frameIDs.indices.contains(index) else {
            throw StripStoreError.frameIndexOutOfRange(index)
        }
        let package = packageURL(for: recipe.id)
        guard FileManager.default.fileExists(atPath: package.path(percentEncoded: false)) else {
            throw StripStoreError.notFound(recipe.id)
        }

        let replaced = recipe.frameIDs[index]
        let arrival = UUID()
        try ImageCodec.encodePNG(image).write(
            to: frameURL(recipeID: recipe.id, frameID: arrival), options: .atomic
        )

        var updated = recipe
        updated.frameIDs[index] = arrival
        try update(updated)

        // The strip is already correct by this point, so a failure to tidy up
        // must not throw away a retake the user just sat through.
        try? FileManager.default.removeItem(
            at: frameURL(recipeID: recipe.id, frameID: replaced)
        )
        return updated
    }

    /// Copies an image into a strip's own package and returns its id. The
    /// directory is created on first use, so a strip that never used one carries no empty folder.
    public func saveAsset(_ image: CGImage, in id: UUID) throws -> UUID {
        let package = packageURL(for: id)
        guard FileManager.default.fileExists(atPath: package.path(percentEncoded: false)) else {
            throw StripStoreError.notFound(id)
        }
        try FileManager.default.createDirectory(
            at: package.appending(path: "assets", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        let assetID = UUID()
        try ImageCodec.encodePNG(image).write(
            to: assetURL(recipeID: id, assetID: assetID), options: .atomic
        )
        return assetID
    }

    public func loadAsset(_ assetID: UUID, in id: UUID) throws -> CGImage {
        guard let data = try? Data(contentsOf: assetURL(recipeID: id, assetID: assetID)) else {
            throw StripStoreError.missingAsset(assetID)
        }
        return try ImageCodec.decodePNG(data)
    }

    public func load(id: UUID) throws -> StripRecipe {
        let url = packageURL(for: id).appending(path: "recipe.json")
        guard let data = try? Data(contentsOf: url) else {
            throw StripStoreError.notFound(id)
        }
        return try Self.decodeRecipe(data)
    }

    private static func decodeRecipe(_ data: Data) throws -> StripRecipe {
        do {
            return try RecipeCoding.decoder().decode(StripRecipe.self, from: data)
        } catch let error as DecodingError {
            throw StripStoreError.unreadableRecipe(TemplateImport.describe(error))
        }
    }

    /// Frames in `recipe.frameIDs` order, ready to hand to the renderer.
    public func loadFrames(for recipe: StripRecipe) throws -> [CGImage] {
        try recipe.frameIDs.map { frameID in
            let url = frameURL(recipeID: recipe.id, frameID: frameID)
            guard let data = try? Data(contentsOf: url) else {
                throw StripStoreError.missingFrame(frameID)
            }
            return try ImageCodec.decodePNG(data)
        }
    }

    /// Every stored strip, newest first, with the packages that do not read
    /// and why. One bad strip must not hide the rest.
    public func listing() -> Listing<StripRecipe> {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: stripsURL, includingPropertiesForKeys: nil
        ) else {
            return Listing()
        }
        var listing = Self.recipes(in: contents)
        // Ties break on id so the order is total — an arbitrary order for
        // equal keys is a flake waiting for a fast machine.
        listing.items.sort {
            $0.createdAt == $1.createdAt
                ? $0.id.uuidString < $1.id.uuidString
                : $0.createdAt > $1.createdAt
        }
        return listing
    }

    public func listRecipes() throws -> [StripRecipe] {
        listing().items
    }

    /// How many stored strips name each template id. Unlike `listRecipes()`,
    /// a `Strips/` that exists and cannot be listed throws: this count is what
    /// guards a template's removal and its shot count, so it MUST NOT fail open.
    public func templateUsage() throws -> [String: Int] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: stripsURL.path(percentEncoded: false)) else {
            return [:]
        }
        let contents = try manager.contentsOfDirectory(
            at: stripsURL, includingPropertiesForKeys: nil
        )
        return Self.recipes(in: contents).items.reduce(into: [:]) { usage, recipe in
            usage[recipe.templateID, default: 0] += 1
        }
    }

    private static func recipes(in contents: [URL]) -> Listing<StripRecipe> {
        var listing = Listing<StripRecipe>()
        for url in contents.filter({ $0.pathExtension == packageExtension })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let data = try Data(contentsOf: url.appending(path: "recipe.json"))
                listing.items.append(try decodeRecipe(data))
            } catch {
                listing.skipped.append(.init(url: url, reason: error.localizedDescription))
            }
        }
        return listing
    }

    /// Deletes every frame and picture in the package that no recipe names.
    /// MUST run only after the recipe that stopped naming a file is on disk.
    /// `pending` is a recipe not yet written, whose files are kept as well.
    /// `recipe.json` is never touched.
    public func collectGarbage(in id: UUID, keeping pending: StripRecipe? = nil) throws {
        let recipes = [try load(id: id)] + (pending.map { [$0] } ?? [])
        let package = packageURL(for: id)
        try removePictures(
            in: package.appending(path: "frames", directoryHint: .isDirectory),
            except: Set(recipes.flatMap(\.frameIDs))
        )
        try removePictures(
            in: package.appending(path: "assets", directoryHint: .isDirectory),
            except: Set(recipes.flatMap(Self.assetIDs))
        )
    }

    /// Deletes the staging directories a save left when the app died mid-write.
    /// MUST NOT run while a save is in progress.
    public func sweepStaging() throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: stripsURL.path(percentEncoded: false)) else { return }
        for url in try manager.contentsOfDirectory(at: stripsURL, includingPropertiesForKeys: nil)
        where url.lastPathComponent.hasPrefix(Self.stagingPrefix) {
            try manager.removeItem(at: url)
        }
    }

    private static func assetIDs(of recipe: StripRecipe) -> [UUID] {
        [recipe.style?.background, recipe.backdrop].compactMap {
            if case .image(let id)? = $0 { id } else { nil }
        }
    }

    private func removePictures(in directory: URL, except kept: Set<UUID>) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path(percentEncoded: false)) else { return }
        for url in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where url.pathExtension == "png" {
            if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
               kept.contains(id) {
                continue
            }
            try manager.removeItem(at: url)
        }
    }

    public func delete(id: UUID) throws {
        let url = packageURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw StripStoreError.notFound(id)
        }
        try FileManager.default.removeItem(at: url)
    }

    func frameURL(recipeID: UUID, frameID: UUID) -> URL {
        packageURL(for: recipeID).appending(path: "frames/\(frameID.uuidString).png")
    }

    func assetURL(recipeID: UUID, assetID: UUID) -> URL {
        packageURL(for: recipeID).appending(path: "assets/\(assetID.uuidString).png")
    }
}
