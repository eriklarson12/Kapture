import Foundation

public enum TemplateStoreError: Error, Equatable {
    case notFound(String)
}

extension TemplateStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound(let id):
            "The template “\(id)” is no longer installed. Choose another template."
        }
    }
}

/// Whether an install displaced a template already there.
public enum TemplateInstall: Equatable {
    case added
    case replaced
}

/// User templates on disk, one JSON file each, beside the strips (ADR-014).
///
/// ```
/// <root>/Templates/<template-id>.json
/// ```
///
/// Referenced by a recipe, never copied — a template edit moves every strip
/// that used it, but deleting the file stops those strips rendering.
public struct TemplateStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var templatesURL: URL {
        root.appending(path: "Templates", directoryHint: .isDirectory)
    }

    public func fileURL(for id: String) -> URL {
        templatesURL.appending(path: "\(id).json")
    }

    /// Every user template, by name, with the files that do not import and
    /// why. A missing `Templates/` dir means a fresh install.
    public func listing() -> Listing<StripTemplate> {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: templatesURL, includingPropertiesForKeys: nil
        ) else {
            return Listing()
        }
        var listing = Listing<StripTemplate>()
        for url in contents.filter({ $0.pathExtension == "json" })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                listing.items.append(try TemplateImport.decode(Data(contentsOf: url)))
            } catch {
                listing.skipped.append(.init(url: url, reason: error.localizedDescription))
            }
        }
        // Ties break on id so the order is total; two templates may genuinely share a name.
        listing.items.sort { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
        return listing
    }

    public func load() throws -> [StripTemplate] {
        listing().items
    }

    /// Validates, then writes. `TemplateImport.encode` is what validates, so a
    /// caller cannot install something the importer would have refused.
    ///
    /// `stripsInUse` is how many stored strips name `template.id`. While it is
    /// above zero, a replacement MUST keep the shot count (ADR-015).
    @discardableResult
    public func install(_ template: StripTemplate, stripsInUse: Int) throws -> TemplateInstall {
        let data = try TemplateImport.encode(template)
        let url = fileURL(for: template.id)
        let existed = FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        // A file that no longer decodes is already rendering nothing, so it
        // has no shot count left to protect.
        if existed, stripsInUse > 0,
           let current = try? TemplateImport.decode(Data(contentsOf: url)),
           current.frameCount != template.frameCount {
            throw TemplateImportError.shotCountLocked(id: template.id, stripsInUse: stripsInUse)
        }
        try FileManager.default.createDirectory(
            at: templatesURL, withIntermediateDirectories: true
        )
        // One small file needs no staging directory of its own; `.atomic`
        // already writes aside and renames.
        try data.write(to: url, options: .atomic)
        return existed ? .replaced : .added
    }

    public func remove(id: String) throws {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw TemplateStoreError.notFound(id)
        }
        try FileManager.default.removeItem(at: url)
    }

    /// The built-ins plus these, in one dictionary — the only lookup
    /// `RecipeRenderer` uses. Static, so a caller already holding loaded templates merges the same way.
    public static func catalogue(with userTemplates: [StripTemplate]) -> [String: StripTemplate] {
        var merged = BuiltInTemplates.byID
        for template in userTemplates { merged[template.id] = template }
        return merged
    }

    /// The catalogue as it stands on disk.
    public func catalogue() throws -> [String: StripTemplate] {
        Self.catalogue(with: try load())
    }
}
