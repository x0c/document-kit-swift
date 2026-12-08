import Foundation

/// Durable JSON snapshot written before conflict resolution or when a source
/// file disappears so no user edits or cloud versions are ever lost.
public struct DocumentRecoveryRecord: Codable, Sendable, Equatable {
    public let originalURL: URL
    public let createdAt: Date
    public let base: String?
    public let local: String
    public let disk: Data?
    public let cloudVersions: [Data]

    public init(
        originalURL: URL,
        createdAt: Date = Date(),
        base: String?,
        local: String,
        disk: Data?,
        cloudVersions: [Data] = []
    ) {
        self.originalURL = originalURL
        self.createdAt = createdAt
        self.base = base
        self.local = local
        self.disk = disk
        self.cloudVersions = cloudVersions
    }
}

public struct DocumentRecoveryStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    @discardableResult
    public func record(
        url: URL,
        base: String?,
        local: String,
        disk: Data?,
        cloudVersions: [Data] = [],
        fileManager: FileManager = FileManager()
    ) throws -> URL {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let record = DocumentRecoveryRecord(
            originalURL: url,
            createdAt: Date(),
            base: base,
            local: local,
            disk: disk,
            cloudVersions: cloudVersions
        )
        let data = try JSONEncoder().encode(record)
        let destination = directory.appendingPathComponent("\(UUID().uuidString).json")
        try data.write(to: destination, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return destination
    }
}
