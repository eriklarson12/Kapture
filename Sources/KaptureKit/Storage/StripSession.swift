import CoreGraphics
import Foundation
import Observation

/// The strip on screen: the recipe it is meant to be, and the last image that
/// rendered from it. The one path from an edit to disk.
///
/// An edit lands on `recipe` before anything awaits, so a second edit starts
/// from the first rather than from whatever last finished rendering. Only the
/// latest render counts: a superseded one neither persists nor reports.
///
/// Files the recipe on disk stopped naming are deleted after that recipe is
/// written. A file being written is named by no recipe yet, so no collection
/// runs while one is in flight.
@MainActor
@Observable
public final class StripSession {
    /// The intended recipe. Ahead of `image` while a render is in flight.
    public private(set) var recipe: StripRecipe
    /// The last render that succeeded.
    public private(set) var image: CGImage?

    /// What `recipe.json` holds, so a failed render can fall back to it.
    @ObservationIgnored private var persisted: StripRecipe
    @ObservationIgnored private var generation = 0
    /// True while a retake's frame is being written. An edit then lands on
    /// `recipe` and waits for the retake's render to carry it.
    @ObservationIgnored private var isReplacing = false
    @ObservationIgnored private var writesInFlight = 0
    /// A collection was due while a write was in flight.
    @ObservationIgnored private var collectionOwed = false
    @ObservationIgnored private var collecting: Task<Void, Never>?
    @ObservationIgnored private let store: StripStore
    @ObservationIgnored private let render: @Sendable (StripRecipe) async throws -> CGImage

    /// `recipe` MUST already be on disk; the session only ever updates it.
    public init(
        recipe: StripRecipe,
        image: CGImage? = nil,
        store: StripStore,
        render: @escaping @Sendable (StripRecipe) async throws -> CGImage
    ) {
        self.recipe = recipe
        self.image = image
        self.persisted = recipe
        self.store = store
        self.render = render
    }

    /// Applies `mutate` now, then renders and persists. Returns quietly when a
    /// later edit supersedes this one; throws only for the latest.
    public func edit(_ mutate: (inout StripRecipe) -> Void) async throws {
        guard apply(mutate) else { return }
        try await renderLatest()
    }

    /// Writes a file into the package off the main actor, then edits with what
    /// the write returned. `recipe` names the file before any collection can run.
    @discardableResult
    public func edit<T: Sendable>(
        writing work: @escaping @Sendable (StripStore, UUID) throws -> T,
        _ mutate: (inout StripRecipe, T) -> Void
    ) async throws -> T {
        let written: T
        do {
            written = try await write(work)
        } catch {
            writesInFlight -= 1
            throw error
        }
        let renders = apply { mutate(&$0, written) }
        writesInFlight -= 1
        if renders {
            try await renderLatest()
        } else if collectionOwed {
            await collectGarbage()
        }
        return written
    }

    /// Lands `mutate` on `recipe`. True when there is a render to start.
    private func apply(_ mutate: (inout StripRecipe) -> Void) -> Bool {
        var edited = recipe
        mutate(&edited)
        guard edited != recipe else { return false }
        recipe = edited
        return !isReplacing
    }

    /// Swaps one frame on disk, starting from the intended recipe so a pending
    /// edit is carried rather than overwritten. The PNG encode runs off the
    /// main actor; the frame ids land on `recipe` once it returns.
    public func replaceFrame(_ image: CGImage, at index: Int) async throws {
        // Supersedes any render in flight, so none can write a recipe naming
        // the frame this is about to delete.
        generation &+= 1
        isReplacing = true
        let base = recipe
        let updated: StripRecipe
        do {
            updated = try await write { store, _ in
                try store.replaceFrame(image, at: index, in: base)
            }
        } catch {
            writesInFlight -= 1
            isReplacing = false
            // The superseded renders never landed, so this one shows the
            // edits they carried.
            try? await renderLatest()
            throw error
        }
        writesInFlight -= 1
        isReplacing = false
        persisted = updated
        var merged = recipe
        merged.frameIDs = updated.frameIDs
        recipe = merged
        // The store's delete of the old frame is best-effort.
        await collectGarbage()
        try await renderLatest()
    }

    /// Re-renders after a template moved underneath the recipe. Writes only
    /// when it supersedes an edit that never got to.
    public func refresh() async throws {
        guard !isReplacing else { return }
        try await renderLatest()
    }

    private func renderLatest() async throws {
        generation &+= 1
        let mine = generation
        let target = recipe
        var picturesMoved = false
        do {
            let rendered = try await render(target)
            guard mine == generation else { return }
            if target != persisted {
                picturesMoved = target.style?.background != persisted.style?.background
                    || target.backdrop != persisted.backdrop
                try store.update(target)
                persisted = target
            }
            image = rendered
        } catch {
            guard mine == generation else { return }
            recipe = persisted
            throw error
        }
        if picturesMoved || collectionOwed {
            await collectGarbage()
        }
    }

    /// The caller MUST decrement `writesInFlight` once `recipe` names what
    /// the write made, or once it failed.
    private func write<T: Sendable>(
        _ work: @escaping @Sendable (StripStore, UUID) throws -> T
    ) async throws -> T {
        writesInFlight += 1
        await collecting?.value
        let store = self.store
        let id = recipe.id
        return try await Task.detached(priority: .userInitiated) {
            try work(store, id)
        }.value
    }

    /// Keeps what `recipe` names as well as what is on disk, so an edit
    /// still rendering never loses its picture. A failure is left for the
    /// next collection: tidying up must not fail an edit.
    private func collectGarbage() async {
        guard writesInFlight == 0 else {
            collectionOwed = true
            return
        }
        collectionOwed = false
        let store = self.store
        let keep = recipe
        let previous = collecting
        let task = Task.detached(priority: .utility) {
            await previous?.value
            try? store.collectGarbage(in: keep.id, keeping: keep)
        }
        collecting = task
        await task.value
    }
}
