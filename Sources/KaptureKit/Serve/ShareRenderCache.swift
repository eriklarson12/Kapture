import Foundation

/// The two files a phone can take away.
public enum ShareAsset: Hashable, Sendable {
    case png
    case gif
}

/// Renders the shared strip once per asset rather than once per request. The
/// page embeds the PNG, so without this every page load is a 300 dpi render.
///
/// Keyed on the recipe value, so an edit to the shared strip renders afresh.
/// A template edit changes what a recipe means without changing it, so the
/// owner calls `invalidate()` when the catalogue moves.
@MainActor
public final class ShareRenderCache {
    public typealias Render = @Sendable (StripRecipe, ShareAsset) async throws -> Data

    private let render: Render
    private var recipe: StripRecipe?
    private var renders: [ShareAsset: Task<Data, any Error>] = [:]

    public init(render: @escaping Render) {
        self.render = render
    }

    /// A request for the recipe already held joins its render, finished or
    /// still running. A failed render is dropped, so the next request retries.
    public func data(for recipe: StripRecipe, _ asset: ShareAsset) async throws -> Data {
        if recipe != self.recipe {
            self.recipe = recipe
            renders = [:]
        }

        let task: Task<Data, any Error>
        if let running = renders[asset] {
            task = running
        } else {
            let render = self.render
            task = Task { try await render(recipe, asset) }
            renders[asset] = task
        }

        do {
            return try await task.value
        } catch {
            if renders[asset] == task { renders[asset] = nil }
            throw error
        }
    }

    /// Drops everything held, for when the same recipe would now render differently.
    public func invalidate() {
        recipe = nil
        renders = [:]
    }
}
