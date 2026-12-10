import CoreGraphics
import Foundation
import Testing
@testable import KaptureKit

/// A render that waits until the test says how it ends, so two edits can be
/// held in flight at once and finished in any order.
@MainActor
private final class RenderGate {
    private(set) var recipes: [StripRecipe] = []
    private var continuations: [CheckedContinuation<CGImage, any Error>?] = []

    func render(_ recipe: StripRecipe) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            recipes.append(recipe)
            continuations.append(continuation)
        }
    }

    func waitForRequests(_ count: Int) async {
        while recipes.count < count { await Task.yield() }
    }

    func succeed(_ index: Int, with image: CGImage) {
        continuations[index]?.resume(returning: image)
        continuations[index] = nil
    }

    func fail(_ index: Int) {
        continuations[index]?.resume(throwing: RenderFailure())
        continuations[index] = nil
    }
}

private struct RenderFailure: Error {}

@MainActor
@Suite("StripSession", .timeLimit(.minutes(1)))
struct StripSessionTests {
    private let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "KaptureTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func withSession(
        _ body: (StripSession, RenderGate, StripStore, StripRecipe) async throws -> Void
    ) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StripStore(root: root)
        let frames = (0..<4).map {
            CaptureFrame(index: $0, image: TestImage.solid(width: 64, height: 48, gray: 0.2))
        }
        let recipe = try store.save(frames: frames, templateID: "classic-strip")
        let gate = RenderGate()
        let session = StripSession(recipe: recipe, store: store) { recipe in
            try await gate.render(recipe)
        }
        try await body(session, gate, store, recipe)
    }

    private func recipeBytes(_ store: StripStore, _ id: UUID) throws -> Data {
        try Data(contentsOf: store.packageURL(for: id).appending(path: "recipe.json"))
    }

    private static let imageA = TestImage.solid(width: 4, height: 4, gray: 0.1)
    private static let imageB = TestImage.solid(width: 4, height: 4, gray: 0.9)

    @Test("two edits to different fields inside one render both survive")
    func overlappingEditsStack() async throws {
        try await withSession { session, gate, store, original in
            let first = Task { try await session.edit { $0.caption = "Ada" } }
            await gate.waitForRequests(1)
            let second = Task { try await session.edit { $0.filter = .sepia } }
            await gate.waitForRequests(2)

            gate.succeed(0, with: Self.imageA)
            try await first.value
            gate.succeed(1, with: Self.imageB)
            try await second.value

            #expect(session.recipe.caption == "Ada")
            #expect(session.recipe.filter == .sepia)
            #expect(session.image === Self.imageB)
            let disk = try store.load(id: original.id)
            #expect(disk == session.recipe)
        }
    }

    @Test("a superseded render neither writes nor shows")
    func supersededRenderNeverWrites() async throws {
        try await withSession { session, gate, store, original in
            let before = try recipeBytes(store, original.id)
            let first = Task { try await session.edit { $0.caption = "Ada" } }
            await gate.waitForRequests(1)
            let second = Task { try await session.edit { $0.filter = .sepia } }
            await gate.waitForRequests(2)

            gate.succeed(0, with: Self.imageA)
            try await first.value
            #expect(try recipeBytes(store, original.id) == before)
            #expect(session.image == nil)

            gate.succeed(1, with: Self.imageB)
            try await second.value
            #expect(session.image === Self.imageB)
        }
    }

    @Test("a retake while an edit is pending keeps the edit and names the new frame")
    func retakeCarriesPendingEdit() async throws {
        try await withSession { session, gate, store, original in
            let edit = Task { try await session.edit { $0.caption = "Ada" } }
            await gate.waitForRequests(1)
            let retake = Task {
                try await session.replaceFrame(
                    TestImage.solid(width: 64, height: 48, gray: 0.8), at: 1
                )
            }
            await gate.waitForRequests(2)
            gate.succeed(0, with: Self.imageA)
            gate.succeed(1, with: Self.imageB)
            try await edit.value
            try await retake.value

            #expect(session.recipe.caption == "Ada")
            #expect(session.recipe.frameIDs[1] != original.frameIDs[1])
            let disk = try store.load(id: original.id)
            #expect(disk == session.recipe)
            #expect(try store.loadFrames(for: disk).count == 4)
        }
    }

    @Test("an edit begun after a retake names the new frame")
    func editAfterRetakeNamesNewFrame() async throws {
        try await withSession { session, gate, store, original in
            let retake = Task {
                try await session.replaceFrame(
                    TestImage.solid(width: 64, height: 48, gray: 0.8), at: 1
                )
            }
            await gate.waitForRequests(1)
            let arrival = session.recipe.frameIDs[1]
            #expect(arrival != original.frameIDs[1])

            let edit = Task { try await session.edit { $0.caption = "Ada" } }
            await gate.waitForRequests(2)
            #expect(gate.recipes[1].frameIDs[1] == arrival)
            gate.succeed(0, with: Self.imageA)
            gate.succeed(1, with: Self.imageB)
            try await retake.value
            try await edit.value

            let disk = try store.load(id: original.id)
            #expect(disk.frameIDs[1] == arrival)
            #expect(disk.caption == "Ada")
            #expect(try store.loadFrames(for: disk).count == 4)
        }
    }

    @Test("a failing render reverts the recipe and leaves recipe.json untouched")
    func failureReverts() async throws {
        try await withSession { session, gate, store, original in
            let before = try recipeBytes(store, original.id)
            let edit = Task { try await session.edit { $0.caption = "Ada" } }
            await gate.waitForRequests(1)
            #expect(session.recipe.caption == "Ada")

            gate.fail(0)
            await #expect(throws: RenderFailure.self) { try await edit.value }
            #expect(session.recipe == original)
            #expect(try recipeBytes(store, original.id) == before)
        }
    }
}
