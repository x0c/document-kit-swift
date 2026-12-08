import Foundation

/// Recognizes and self-heals AppKit/TextEdit safe-save transient backup paths
/// (`<name>.sb-<hex>-<token>`).
public enum SafeSavePath {
    /// Safe-save writers (TextEdit/AppKit) move a document to
    /// `<name>.sb-<hex>-<token>` while writing and delete that backup once the
    /// original path holds the new bytes. A URL persisted inside that window is
    /// not a missing document; the sibling original owns the content.
    public static func resolvedSourceURL(for url: URL, fileManager: FileManager = FileManager()) -> URL {
        guard !fileManager.fileExists(atPath: url.path) else { return url }
        guard let original = safeSaveSourceURL(for: url),
              fileManager.fileExists(atPath: original.path) else { return url }
        return original
    }

    /// Backup sibling for a document whose writer is mid safe save. Only the
    /// observed `<name>.sb-<hex>-<token>` shape qualifies, and it must be a
    /// direct sibling of the original name.
    public static func safeSaveBackupURL(for url: URL, fileManager: FileManager = FileManager()) -> URL? {
        let folder = url.deletingLastPathComponent()
        guard let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return nil }
        let prefix = url.lastPathComponent + ".sb-"
        for name in names where name.hasPrefix(prefix) {
            let candidate = folder.appendingPathComponent(name)
            if safeSaveSourceURL(for: candidate) == url { return candidate }
        }
        return nil
    }

    /// Recognizes only the observed backup shape, so an ordinary file whose
    /// name merely contains `.sb-` is never repointed at a sibling.
    public static func safeSaveSourceURL(for url: URL) -> URL? {
        let name = url.lastPathComponent
        guard let marker = name.range(of: ".sb-", options: .backwards),
              marker.lowerBound != name.startIndex else { return nil }
        let token = name[marker.upperBound...]
        let parts = token.split(separator: "-", omittingEmptySubsequences: false)
        guard let head = parts.first, head.count >= 6,
              head.allSatisfy(\.isHexDigit),
              parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        let original = String(name[..<marker.lowerBound])
        guard !original.isEmpty, !original.hasSuffix(".") else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent(original)
    }
}
