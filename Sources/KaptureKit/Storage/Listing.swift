import Foundation

/// What a directory held: the items that read, and the files that did not,
/// each with the reason a person can act on. One bad file must not hide the
/// rest, and must not vanish without saying so either.
public struct Listing<Item> {
    public struct Skipped: Equatable, Sendable {
        public let url: URL
        public let reason: String

        public init(url: URL, reason: String) {
            self.url = url
            self.reason = reason
        }
    }

    public var items: [Item]
    public var skipped: [Skipped]

    public init(items: [Item] = [], skipped: [Skipped] = []) {
        self.items = items
        self.skipped = skipped
    }
}

extension Listing: Equatable where Item: Equatable {}
extension Listing: Sendable where Item: Sendable {}
