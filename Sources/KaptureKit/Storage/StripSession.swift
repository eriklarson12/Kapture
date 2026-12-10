import CoreGraphics
import Foundation
import Observation

/// The strip on screen: the recipe it is meant to be, and the last image that
/// rendered from it. The one path from an edit to disk.
///
/// An edit lands on `recipe` before anything awaits, so a second edit starts
/// from the first rather than from whatever last finished rendering. Only the
/// latest render counts: a superseded one neither persists nor reports.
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
        var edited = recipe
        mutate(&edited)
        guard edited != recipe else { return }
        recipe = edited
        try await renderLatest()
    }

    /// Swaps one frame on disk, starting from the intended recipe so a pending
    /// edit is carried rather than overwritten.
    public func replaceFrame(_ image: CGImage, at index: Int) async throws {
        let updated = try store.replaceFrame(image, at: index, in: recipe)
        persisted = updated
        recipe = updated
        try await renderLatest()
    }

    /// Re-renders after a template moved underneath the recipe. Writes only
    /// when it supersedes an edit that never got to.
    public func refresh() async throws {
        try await renderLatest()
    }

    private func renderLatest() async throws {
        generation &+= 1
        let mine = generation
        let target = recipe
        do {
            let rendered = try await render(target)
            guard mine == generation else { return }
            if target != persisted {
                try store.update(target)
                persisted = target
            }
            image = rendered
        } catch {
            guard mine == generation else { return }
            recipe = persisted
            throw error
        }
    }
}
