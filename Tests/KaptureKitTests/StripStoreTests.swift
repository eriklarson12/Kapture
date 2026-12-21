import CoreGraphics
import Foundation
import Testing
@testable import KaptureKit

@Suite("StripStore")
struct StripStoreTests {
    private func withStore(_ body: (StripStore) throws -> Void) throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "KaptureTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(StripStore(root: root))
    }

    private func makeFrames(_ count: Int = 4) -> [CaptureFrame] {
        (0..<count).map {
            CaptureFrame(index: $0, image: TestImage.solid(width: 64, height: 48, gray: CGFloat($0) / 10))
        }
    }

    @Test("a saved strip loads back identically")
    func roundTrip() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let loaded = try store.load(id: saved.id)
            #expect(loaded == saved)
        }
    }

    @Test("frames come back in frameIDs order, pixel for pixel")
    func frameOrderAndFidelity() throws {
        try withStore { store in
            let frames = makeFrames()
            let recipe = try store.save(frames: frames, templateID: "classic-strip")
            #expect(recipe.frameIDs == frames.map(\.id))

            let loaded = try store.loadFrames(for: recipe)
            #expect(loaded.count == 4)
            for (original, restored) in zip(frames, loaded) {
                #expect(TestImage.pixels(restored) == TestImage.pixels(original.image))
            }
        }
    }

    /// Frames arrive from the driver in order, but the store must not depend on
    /// that: `index` is the slot, and a retaken frame (item 2.5) arrives late.
    @Test("shuffled frames are stored in index order")
    func sortsByIndex() throws {
        try withStore { store in
            let frames = makeFrames()
            let recipe = try store.save(frames: frames.reversed(), templateID: "classic-strip")
            #expect(recipe.frameIDs == frames.map(\.id))
        }
    }

    @Test("a strip is one directory, and deleting it is one operation")
    func deleteRemovesPackage() throws {
        try withStore { store in
            let recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let package = store.packageURL(for: recipe.id)
            #expect(FileManager.default.fileExists(atPath: package.path(percentEncoded: false)))

            try store.delete(id: recipe.id)
            #expect(FileManager.default.fileExists(atPath: package.path(percentEncoded: false)) == false)
            let listed = try store.listRecipes()
            #expect(listed.isEmpty)
        }
    }

    @Test("lists every stored strip, newest first")
    func listsNewestFirst() throws {
        try withStore { store in
            // Timestamps spelled out: two saves landing in the same millisecond
            // would test the sort's tie-break, not the ordering it claims to.
            var older = try store.save(frames: makeFrames(1), templateID: "classic-strip")
            older.createdAt = StripRecipe.storable(Date(timeIntervalSinceNow: -60))
            try store.update(older)
            let newer = try store.save(frames: makeFrames(1), templateID: "wide-strip")

            let listed = try store.listRecipes()
            #expect(listed.count == 2)
            #expect(listed.first?.id == newer.id)
            #expect(listed.last?.id == older.id)
        }
    }

    @Test("an empty store lists nothing rather than throwing")
    func emptyStore() throws {
        try withStore { store in
            let listed = try store.listRecipes()
            #expect(listed.isEmpty)
        }
    }

    /// The gallery reads this. A strip that drops out with nothing to say why
    /// looks like a strip that was never shot.
    @Test("a package whose recipe does not decode is skipped and named")
    func corruptRecipeSkipped() throws {
        try withStore { store in
            let good = try store.save(frames: makeFrames(1), templateID: "classic-strip")
            let bad = try store.save(frames: makeFrames(1), templateID: "classic-strip")
            let package = store.packageURL(for: bad.id)
            try Data("{ not a recipe".utf8).write(to: package.appending(path: "recipe.json"))

            let listing = store.listing()
            #expect(listing.items.map(\.id) == [good.id])
            #expect(listing.skipped.count == 1)
            let skipped = try #require(listing.skipped.first)
            #expect(skipped.url.standardizedFileURL.path(percentEncoded: false)
                == package.standardizedFileURL.path(percentEncoded: false))
            #expect(skipped.reason == StripStoreError.unreadableRecipe("It is not valid JSON.")
                .localizedDescription)
            #expect(try store.listRecipes().map(\.id) == [good.id])
        }
    }

    @Test("a package missing a frame file fails loudly")
    func missingFrame() throws {
        try withStore { store in
            let recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let orphaned = recipe.frameIDs[1]
            try FileManager.default.removeItem(
                at: store.frameURL(recipeID: recipe.id, frameID: orphaned)
            )

            #expect(throws: StripStoreError.missingFrame(orphaned)) {
                try store.loadFrames(for: recipe)
            }
        }
    }

    @Test("loading a strip that was never saved reports which one")
    func notFound() throws {
        try withStore { store in
            let id = UUID()
            #expect(throws: StripStoreError.notFound(id)) {
                try store.load(id: id)
            }
        }
    }

    @Test("update rewrites the recipe and leaves the frames alone")
    func updateRewritesRecipe() throws {
        try withStore { store in
            var recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let framesBefore = try store.loadFrames(for: recipe).map(TestImage.pixels)

            recipe.caption = "Summer 2026"
            recipe.style = StripStyle(background: .solid(RGBA(red: 0.9, green: 0.9, blue: 0.85)))
            try store.update(recipe)

            let reloaded = try store.load(id: recipe.id)
            #expect(reloaded == recipe)
            #expect(reloaded.caption == "Summer 2026")
            #expect(reloaded.style?.background == .solid(RGBA(red: 0.9, green: 0.9, blue: 0.85)))

            let framesAfter = try store.loadFrames(for: reloaded).map(TestImage.pixels)
            #expect(framesAfter == framesBefore)
        }
    }

    @Test("updating a strip that was never saved reports which one")
    func updateUnknownStrip() throws {
        try withStore { store in
            let recipe = StripRecipe(templateID: "classic-strip", frameIDs: [UUID()])
            #expect(throws: StripStoreError.notFound(recipe.id)) {
                try store.update(recipe)
            }
        }
    }

    @Test("an updated strip keeps its place in the listing")
    func updateKeepsListing() throws {
        try withStore { store in
            var recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            recipe.templateID = "wide-strip"
            try store.update(recipe)

            let listed = try store.listRecipes()
            #expect(listed.count == 1)
            #expect(listed.first?.templateID == "wide-strip")
        }
    }

    private func frameFileCount(_ store: StripStore, _ id: UUID) throws -> Int {
        try FileManager.default.contentsOfDirectory(
            at: store.packageURL(for: id).appending(path: "frames", directoryHint: .isDirectory),
            includingPropertiesForKeys: nil
        ).count
    }

    @Test("replacing a frame swaps one id and leaves the rest")
    func replaceFrameSwapsOneID() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let replacement = TestImage.solid(width: 64, height: 48, gray: 0.9)
            let updated = try store.replaceFrame(replacement, at: 2, in: saved)

            #expect(updated.frameIDs[2] != saved.frameIDs[2])
            #expect(updated.frameIDs.enumerated().allSatisfy { index, id in
                index == 2 || id == saved.frameIDs[index]
            })
            #expect(try store.load(id: saved.id) == updated)
        }
    }

    /// The old file has to go, or a party's worth of retakes quietly doubles
    /// the strip on disk.
    @Test("replacing a frame leaves no orphan behind")
    func replaceFrameRemovesTheOldFile() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let updated = try store.replaceFrame(
                TestImage.solid(width: 64, height: 48, gray: 0.9), at: 0, in: saved
            )

            #expect(try frameFileCount(store, saved.id) == 4)
            #expect(!FileManager.default.fileExists(
                atPath: store.frameURL(recipeID: saved.id, frameID: saved.frameIDs[0])
                    .path(percentEncoded: false)
            ))
            #expect(try store.loadFrames(for: updated).count == 4)
        }
    }

    @Test("a replaced frame is the image that comes back")
    func replaceFramePersistsPixels() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let replacement = TestImage.solid(width: 64, height: 48, gray: 0.9)
            let updated = try store.replaceFrame(replacement, at: 1, in: saved)

            let frames = try store.loadFrames(for: updated)
            #expect(TestImage.pixels(frames[1]) == TestImage.pixels(replacement))
            #expect(TestImage.red(frames[0], x: 0, y: 0) != TestImage.red(frames[1], x: 0, y: 0))
        }
    }

    @Test("an index outside the strip names itself")
    func replaceFrameOutOfRange() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let replacement = TestImage.solid(width: 64, height: 48, gray: 0.9)
            #expect(throws: StripStoreError.frameIndexOutOfRange(4)) {
                try store.replaceFrame(replacement, at: 4, in: saved)
            }
            #expect(throws: StripStoreError.frameIndexOutOfRange(-1)) {
                try store.replaceFrame(replacement, at: -1, in: saved)
            }
        }
    }

    @Test("replacing a frame of a strip that is gone throws")
    func replaceFrameUnknownStrip() throws {
        try withStore { store in
            let orphan = StripRecipe(templateID: "classic-strip", frameIDs: [UUID()])
            #expect(throws: StripStoreError.notFound(orphan.id)) {
                try store.replaceFrame(
                    TestImage.solid(width: 8, height: 8), at: 0, in: orphan
                )
            }
        }
    }

    @Test("an asset saved into a package loads back, pixel for pixel")
    func assetRoundTrip() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let picture = TestImage.asymmetric(width: 32, height: 24)
            let assetID = try store.saveAsset(picture, in: saved.id)

            let loaded = try store.loadAsset(assetID, in: saved.id)
            #expect(TestImage.pixels(loaded) == TestImage.pixels(picture))
        }
    }

    /// A strip can want a picture on its paper and a different one behind the
    /// person. Two assets, one package, neither shared with anything.
    @Test("a strip holds a paper picture and a backdrop picture at once")
    func twoAssetsInOnePackage() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let paper = TestImage.solid(width: 16, height: 16, gray: 0.9)
            let backdrop = TestImage.asymmetric(width: 16, height: 16)

            let paperID = try store.saveAsset(paper, in: saved.id)
            let backdropID = try store.saveAsset(backdrop, in: saved.id)

            #expect(paperID != backdropID)
            #expect(TestImage.pixels(try store.loadAsset(paperID, in: saved.id))
                == TestImage.pixels(paper))
            #expect(TestImage.pixels(try store.loadAsset(backdropID, in: saved.id))
                == TestImage.pixels(backdrop))
        }
    }

    /// Assets live inside the strip, so deleting the strip takes them with it.
    /// That is the whole of ADR-012: nothing is shared, nothing is counted.
    @Test("deleting a strip takes its assets with it")
    func deleteRemovesAssets() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let assetID = try store.saveAsset(TestImage.solid(width: 8, height: 8), in: saved.id)
            try store.delete(id: saved.id)

            #expect(!FileManager.default.fileExists(
                atPath: store.assetURL(recipeID: saved.id, assetID: assetID)
                    .path(percentEncoded: false)
            ))
        }
    }

    @Test("an asset that is not there names itself")
    func missingAsset() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let absent = UUID()
            #expect(throws: StripStoreError.missingAsset(absent)) {
                try store.loadAsset(absent, in: saved.id)
            }
        }
    }

    /// A strip that never wanted a picture must not carry an empty folder for
    /// one, or every package on disk grows a directory nothing reads.
    @Test("a strip with no assets has no assets folder")
    func noAssetsFolderByDefault() throws {
        try withStore { store in
            let saved = try store.save(frames: makeFrames(), templateID: "classic-strip")
            #expect(!FileManager.default.fileExists(
                atPath: store.packageURL(for: saved.id)
                    .appending(path: "assets", directoryHint: .isDirectory)
                    .path(percentEncoded: false)
            ))
        }
    }

    @Test("templateUsage counts saved strips by template id")
    func templateUsageCounts() throws {
        try withStore { store in
            try store.save(frames: makeFrames(), templateID: "classic-strip")
            try store.save(frames: makeFrames(), templateID: "user-a")
            try store.save(frames: makeFrames(), templateID: "user-a")
            let usage = try store.templateUsage()
            #expect(usage == ["classic-strip": 1, "user-a": 2])
        }
    }

    @Test("templateUsage of a store with no Strips folder is empty")
    func templateUsageFresh() throws {
        try withStore { store in
            let usage = try store.templateUsage()
            #expect(usage.isEmpty)
        }
    }

    /// The count refuses a removal and a shot-count change, so an unreadable
    /// library must not read as one nobody uses.
    @Test("templateUsage throws when Strips cannot be listed")
    func templateUsageUnreadable() throws {
        try withStore { store in
            try store.save(frames: makeFrames(), templateID: "user-a")
            let path = store.stripsURL.path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o755], ofItemAtPath: path
                )
            }
            #expect(throws: (any Error).self) {
                try store.templateUsage()
            }
        }
    }

    private func assetFiles(_ store: StripStore, _ id: UUID) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(
            atPath: store.packageURL(for: id).appending(path: "assets").path(percentEncoded: false)
        ))
    }

    private func picture(_ gray: CGFloat) -> CGImage {
        TestImage.solid(width: 8, height: 8, gray: gray)
    }

    @Test("collectGarbage keeps only the picture the recipe names")
    func collectGarbageDropsReplacedPicture() throws {
        try withStore { store in
            var recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            _ = try store.saveAsset(picture(0.1), in: recipe.id)
            let second = try store.saveAsset(picture(0.9), in: recipe.id)
            recipe.style = StripStyle(background: .image(id: second))
            try store.update(recipe)
            let recipeURL = store.packageURL(for: recipe.id).appending(path: "recipe.json")
            let before = try Data(contentsOf: recipeURL)

            try store.collectGarbage(in: recipe.id)

            #expect(try assetFiles(store, recipe.id) == ["\(second.uuidString).png"])
            #expect(try Data(contentsOf: recipeURL) == before)
            #expect(try store.loadFrames(for: recipe).count == 4)
        }
    }

    @Test("collectGarbage keeps a picture named only by the backdrop")
    func collectGarbageKeepsBackdrop() throws {
        try withStore { store in
            var recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let backdrop = try store.saveAsset(picture(0.5), in: recipe.id)
            recipe.backdrop = .image(id: backdrop)
            try store.update(recipe)

            try store.collectGarbage(in: recipe.id)

            #expect(try assetFiles(store, recipe.id) == ["\(backdrop.uuidString).png"])
        }
    }

    @Test("collectGarbage keeps a paper picture and a backdrop picture together")
    func collectGarbageKeepsBoth() throws {
        try withStore { store in
            var recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let paper = try store.saveAsset(picture(0.2), in: recipe.id)
            let backdrop = try store.saveAsset(picture(0.7), in: recipe.id)
            _ = try store.saveAsset(picture(0.4), in: recipe.id)
            recipe.style = StripStyle(background: .image(id: paper))
            recipe.backdrop = .image(id: backdrop)
            try store.update(recipe)

            try store.collectGarbage(in: recipe.id)

            #expect(try assetFiles(store, recipe.id)
                == ["\(paper.uuidString).png", "\(backdrop.uuidString).png"])
        }
    }

    @Test("collectGarbage removes a frame the recipe does not name")
    func collectGarbageDropsStrayFrame() throws {
        try withStore { store in
            let recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let stray = store.frameURL(recipeID: recipe.id, frameID: UUID())
            try ImageCodec.encodePNG(picture(0.3)).write(to: stray)

            try store.collectGarbage(in: recipe.id)

            #expect(!FileManager.default.fileExists(atPath: stray.path(percentEncoded: false)))
            #expect(try frameFileCount(store, recipe.id) == 4)
            #expect(try store.loadFrames(for: recipe).count == 4)
        }
    }

    /// The session passes the recipe it is still rendering, so a picture an
    /// edit just attached is not collected before `recipe.json` names it.
    @Test("collectGarbage keeps what a pending recipe names")
    func collectGarbageKeepsPending() throws {
        try withStore { store in
            let recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let attached = try store.saveAsset(picture(0.6), in: recipe.id)
            var pending = recipe
            pending.backdrop = .image(id: attached)

            try store.collectGarbage(in: recipe.id, keeping: pending)

            #expect(try assetFiles(store, recipe.id) == ["\(attached.uuidString).png"])
        }
    }

    @Test("collectGarbage of a strip that is gone throws notFound")
    func collectGarbageUnknownStrip() throws {
        try withStore { store in
            let absent = UUID()
            #expect(throws: StripStoreError.notFound(absent)) {
                try store.collectGarbage(in: absent)
            }
        }
    }

    @Test("sweepStaging removes a crash-left staging folder and nothing else")
    func sweepStagingRemovesLeftovers() throws {
        try withStore { store in
            let recipe = try store.save(frames: makeFrames(), templateID: "classic-strip")
            let staging = store.stripsURL.appending(path: ".staging-x", directoryHint: .isDirectory)
            let planted = staging.appending(path: "frames/a.png")
            try FileManager.default.createDirectory(
                at: planted.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try ImageCodec.encodePNG(picture(0.3)).write(to: planted)

            try store.sweepStaging()

            #expect(!FileManager.default.fileExists(atPath: staging.path(percentEncoded: false)))
            #expect(try store.load(id: recipe.id) == recipe)
            #expect(try store.loadFrames(for: recipe).count == 4)
            #expect(try store.listRecipes().map(\.id) == [recipe.id])
        }
    }

    @Test("sweepStaging of a store with no Strips folder does nothing")
    func sweepStagingFresh() throws {
        try withStore { store in
            try store.sweepStaging()
        }
    }

    /// `BoothModel` saves from a detached task so the PNG encode stays off the
    /// main actor. This does not compile unless `CaptureFrame` is `Sendable`.
    @Test("frames saved from a detached task load back pixel-exact")
    func saveOffMainActor() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "KaptureTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StripStore(root: root)
        let frames = makeFrames()

        let recipe = try await Task.detached {
            try store.save(frames: frames, templateID: "classic-strip")
        }.value

        let loaded = try store.loadFrames(for: recipe)
        #expect(loaded.count == 4)
        for (original, restored) in zip(frames, loaded) {
            #expect(TestImage.pixels(restored) == TestImage.pixels(original.image))
        }
    }
}
