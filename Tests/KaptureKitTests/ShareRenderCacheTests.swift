import Foundation
import Testing
@testable import KaptureKit

/// A render that counts its calls and waits until the test says how it ends,
/// so a second request can arrive while the first render is still running.
@MainActor
private final class RenderGate {
    private(set) var calls: [ShareAsset] = []
    private var continuations: [CheckedContinuation<Data, any Error>?] = []

    func render(_ asset: ShareAsset) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            calls.append(asset)
            continuations.append(continuation)
        }
    }

    func waitForCalls(_ count: Int) async {
        while calls.count < count { await Task.yield() }
    }

    func succeed(_ index: Int, with data: Data) {
        continuations[index]?.resume(returning: data)
        continuations[index] = nil
    }

    func fail(_ index: Int) {
        continuations[index]?.resume(throwing: RenderFailure())
        continuations[index] = nil
    }
}

private struct RenderFailure: Error {}

@MainActor
@Suite("ShareRenderCache", .timeLimit(.minutes(1)))
struct ShareRenderCacheTests {
    private let recipe = StripRecipe(
        templateID: "classic-strip", frameIDs: [UUID(), UUID(), UUID(), UUID()]
    )
    private let bytes = Data("strip".utf8)

    private func cache(_ gate: RenderGate) -> ShareRenderCache {
        ShareRenderCache { _, asset in try await gate.render(asset) }
    }

    @Test("two requests for an equal recipe share one render")
    func joinsARunningRender() async throws {
        let gate = RenderGate()
        let cache = cache(gate)
        let recipe = self.recipe

        let first = Task { try await cache.data(for: recipe, .png) }
        let second = Task { try await cache.data(for: recipe, .png) }
        await gate.waitForCalls(1)
        // Both requests are queued on the main actor ahead of the render, so
        // the second has joined by the time the render is running.
        gate.succeed(0, with: bytes)

        #expect(try await first.value == bytes)
        #expect(try await second.value == bytes)
        #expect(gate.calls == [.png])
    }

    @Test("a finished render answers later requests without rendering again")
    func keepsAFinishedRender() async throws {
        let gate = RenderGate()
        let cache = cache(gate)
        let recipe = self.recipe

        let first = Task { try await cache.data(for: recipe, .png) }
        await gate.waitForCalls(1)
        gate.succeed(0, with: bytes)
        _ = try await first.value

        #expect(try await cache.data(for: recipe, .png) == bytes)
        #expect(gate.calls.count == 1)
    }

    @Test("an edited recipe renders again")
    func editedRecipeRendersAgain() async throws {
        let gate = RenderGate()
        let cache = cache(gate)
        var edited = recipe
        edited.caption = "Ada"
        let recipe = self.recipe

        let first = Task { try await cache.data(for: recipe, .png) }
        await gate.waitForCalls(1)
        gate.succeed(0, with: bytes)
        _ = try await first.value

        let second = Task { try await cache.data(for: edited, .png) }
        await gate.waitForCalls(2)
        gate.succeed(1, with: Data("edited".utf8))

        #expect(try await second.value == Data("edited".utf8))
        #expect(gate.calls.count == 2)
    }

    @Test("the PNG and the GIF are cached apart")
    func assetsCachedApart() async throws {
        let gate = RenderGate()
        let cache = cache(gate)
        let recipe = self.recipe
        let png = Data("png".utf8)
        let gif = Data("gif".utf8)

        let first = Task { try await cache.data(for: recipe, .png) }
        await gate.waitForCalls(1)
        gate.succeed(0, with: png)
        let second = Task { try await cache.data(for: recipe, .gif) }
        await gate.waitForCalls(2)
        gate.succeed(1, with: gif)

        #expect(try await first.value == png)
        #expect(try await second.value == gif)
        #expect(try await cache.data(for: recipe, .png) == png)
        #expect(try await cache.data(for: recipe, .gif) == gif)
        #expect(gate.calls == [.png, .gif])
    }

    @Test("a failed render is retried on the next request")
    func failedRenderRetried() async throws {
        let gate = RenderGate()
        let cache = cache(gate)
        let recipe = self.recipe

        let failing = Task { try await cache.data(for: recipe, .png) }
        await gate.waitForCalls(1)
        gate.fail(0)
        await #expect(throws: RenderFailure.self) { try await failing.value }

        let retry = Task { try await cache.data(for: recipe, .png) }
        await gate.waitForCalls(2)
        gate.succeed(1, with: bytes)

        #expect(try await retry.value == bytes)
        #expect(gate.calls.count == 2)
    }

    @Test("invalidate renders the same recipe again")
    func invalidateDropsRenders() async throws {
        let gate = RenderGate()
        let cache = cache(gate)
        let recipe = self.recipe

        let first = Task { try await cache.data(for: recipe, .png) }
        await gate.waitForCalls(1)
        gate.succeed(0, with: bytes)
        _ = try await first.value

        cache.invalidate()
        let second = Task { try await cache.data(for: recipe, .png) }
        await gate.waitForCalls(2)
        gate.succeed(1, with: bytes)
        _ = try await second.value

        #expect(gate.calls.count == 2)
    }
}
