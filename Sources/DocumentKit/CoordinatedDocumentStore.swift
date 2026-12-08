import Foundation

/// Errors specific to coordinated save & reconciliation.
public enum DocumentAccessError: Error, Sendable, Equatable {
    /// Background I/O never changes a live buffer's ancestry. Reconcile
    /// against the latest committed editor text on the main actor instead.
    case reconciliationRequired
    /// A writer is inside a safe save: the source path is briefly absent and
    /// its `<name>.sb-*` backup is present. This is not a missing document.
    case safeSaveInProgress
}

/// Pluggable encoding and writing adapter so consumers can preserve exact
/// byte encodings (e.g. UTF-8 BOM, UTF-16, CRLF) and symlink/permission rules
/// while sharing the full coordinated save, merge, and conflict engine.
public struct DocumentIOCodec: Sendable {
    public let decode: @Sendable (Data) throws -> String?
    public let encode: @Sendable (String) throws -> Data
    public let write: @Sendable (Data, URL) throws -> Void

    public init(
        decode: @escaping @Sendable (Data) throws -> String?,
        encode: @escaping @Sendable (String) throws -> Data,
        write: @escaping @Sendable (Data, URL) throws -> Void
    ) {
        self.decode = decode
        self.encode = encode
        self.write = write
    }

    public static let utf8 = DocumentIOCodec(
        decode: { String(data: $0, encoding: .utf8) },
        encode: { Data($0.utf8) },
        write: { data, url in try data.write(to: url, options: .atomic) }
    )
}

/// Outcome of a coordinated save or external-change reconciliation.
public struct DocumentSyncResult: Sendable, Equatable {
    public let fileURL: URL
    public let content: String
    public let diskContent: String
    public let preservedFileURLs: [URL]
    public let didWrite: Bool
    public let wasExternallyChanged: Bool

    public init(
        fileURL: URL,
        content: String,
        diskContent: String,
        preservedFileURLs: [URL] = [],
        didWrite: Bool = false,
        wasExternallyChanged: Bool = false
    ) {
        self.fileURL = fileURL
        self.content = content
        self.diskContent = diskContent
        self.preservedFileURLs = preservedFileURLs
        self.didWrite = didWrite
        self.wasExternallyChanged = wasExternallyChanged
    }
}

/// Serialized, coordinated document persistence engine implementing:
/// - FIFO ordered saves and reconciliations (`DocumentFileAccess`)
/// - `NSFileCoordinator` read/write claims with initiating `NSFilePresenter`
/// - Safe-save (`.sb-*`) tolerance and backup-path self-healing
/// - Content-baseline external change detection and iCloud `NSFileVersion` capture
/// - Conservative three-way merge (`DocumentTextMerge`)
/// - Automatic non-destructive Keep Both conflict copies (`ExclusiveFilePublisher`)
/// - Durable recovery JSON snapshots (`DocumentRecoveryStore`)
public final class CoordinatedDocumentStore: Sendable {
    public let fileAccess: DocumentFileAccess
    public let recoveryStore: DocumentRecoveryStore
    public let stagingPrefix: String
    public let protectsBlankOverwrite: Bool

    public init(
        recoveryDirectory: URL,
        queueLabel: String = "com.x0c.DocumentKit.files",
        stagingPrefix: String = "documentkit-staging",
        protectsBlankOverwrite: Bool = true
    ) {
        self.fileAccess = DocumentFileAccess(label: queueLabel)
        self.recoveryStore = DocumentRecoveryStore(directory: recoveryDirectory)
        self.stagingPrefix = stagingPrefix
        self.protectsBlankOverwrite = protectsBlankOverwrite
    }

    public static func normalizedFileURL(for url: URL) -> URL {
        url.standardizedFileURL
    }

    public static func isBlankContent(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Registers a freshly opened or explicitly saved document's baseline on
    /// the shared FIFO lane.
    public func registerLoadedDocument(id: UUID, url: URL, content: String) {
        let normalized = Self.normalizedFileURL(for: url)
        fileAccess.sync {
            fileAccess.state.withLock { state in
                state.bindings[id] = normalized
                state.accepted[normalized] = content
                state.written.removeValue(forKey: normalized)
            }
        }
    }

    /// Reads a file through `NSFileCoordinator` on the FIFO lane, self-healing
    /// removed `.sb-*` backup paths.
    public func loadData(at url: URL) throws -> (url: URL, data: Data) {
        try fileAccess.sync {
            let source = SafeSavePath.resolvedSourceURL(for: Self.normalizedFileURL(for: url))
            return try fileAccess.coordinated(at: source, writing: false) { coordinatedURL in
                let data = try Self.readData(at: coordinatedURL)
                return (coordinatedURL, data)
            }
        }
    }

    /// Enqueues a background save or reconcile-only check on the FIFO lane.
    /// Background I/O sets `allowsReconciliation: false` so it never mutates
    /// live buffer ancestry; external changes throw `.reconciliationRequired`
    /// for the main actor to reconcile against the freshest committed buffer.
    public func enqueueSave(
        id: UUID,
        url: URL,
        localContent: String,
        diskBaseline: String?,
        reconcileOnly: Bool = false,
        filePresenter: (any NSFilePresenter & Sendable)? = nil,
        codec: DocumentIOCodec = .utf8,
        completion: @escaping @Sendable (Result<DocumentSyncResult, Error>) -> Void
    ) {
        fileAccess.enqueue {
            completion(Result {
                try self.saveInOrder(
                    id: id,
                    url: url,
                    localContent: localContent,
                    diskBaseline: diskBaseline,
                    allowsReconciliation: false,
                    reconcileOnly: reconcileOnly,
                    filePresenter: filePresenter,
                    codec: codec
                )
            })
        }
    }

    /// Synchronously runs a save or reconciliation on the FIFO lane, draining
    /// any previously enqueued background writes first.
    public func save(
        id: UUID,
        url: URL,
        localContent: String,
        diskBaseline: String?,
        allowsReconciliation: Bool = true,
        reconcileOnly: Bool = false,
        filePresenter: (any NSFilePresenter & Sendable)? = nil,
        codec: DocumentIOCodec = .utf8
    ) throws -> DocumentSyncResult {
        try fileAccess.sync {
            try saveInOrder(
                id: id,
                url: url,
                localContent: localContent,
                diskBaseline: diskBaseline,
                allowsReconciliation: allowsReconciliation,
                reconcileOnly: reconcileOnly,
                filePresenter: filePresenter,
                codec: codec
            )
        }
    }

    public func isSafeSaveInProgress(url: URL) -> Bool {
        SafeSavePath.safeSaveBackupURL(for: Self.normalizedFileURL(for: url)) != nil
    }

    public func noteExternalMove(id: UUID, from source: URL, to destination: URL) {
        let normalizedSource = Self.normalizedFileURL(for: source)
        let normalizedDestination = Self.normalizedFileURL(for: destination)
        fileAccess.sync {
            fileAccess.state.withLock { state in
                guard state.bindings[id] == normalizedSource else { return }
                state.bindings[id] = normalizedDestination
                state.accepted[normalizedDestination] = state.accepted.removeValue(forKey: normalizedSource)
                state.written[normalizedDestination] = state.written.removeValue(forKey: normalizedSource)
            }
        }
    }

    public func releaseDocument(id: UUID) {
        fileAccess.sync {
            fileAccess.state.withLock { state in
                guard let url = state.bindings.removeValue(forKey: id),
                      !state.bindings.values.contains(url) else { return }
                state.accepted.removeValue(forKey: url)
                state.written.removeValue(forKey: url)
            }
        }
    }

    /// Publishes an explicit user-requested Save Copy without ever overwriting
    /// an existing destination.
    public func saveCopy(data: Data, to destination: URL) throws -> URL {
        try fileAccess.sync {
            try fileAccess.coordinated(at: destination.deletingLastPathComponent(), writing: true) { _ in
                try ExclusiveFilePublisher.exclusivePublish(
                    data: data,
                    named: destination.lastPathComponent,
                    in: destination.deletingLastPathComponent(),
                    stagingPrefix: stagingPrefix
                )
            }
        }
    }

    // MARK: - Core ordered save & reconciliation

    private func saveInOrder(
        id: UUID,
        url inputURL: URL,
        localContent: String,
        diskBaseline: String?,
        allowsReconciliation: Bool,
        reconcileOnly: Bool,
        filePresenter: (any NSFilePresenter & Sendable)?,
        codec: DocumentIOCodec
    ) throws -> DocumentSyncResult {
        // Empty on-disk documents can still receive an external update. A
        // deliberate local clear, however, preserves the blank-content guard
        // when enabled so accidental clear does not clobber disk.
        if protectsBlankOverwrite,
           Self.isBlankContent(localContent),
           !DocumentTextMerge.utf8Equals(localContent, diskBaseline) {
            return DocumentSyncResult(
                fileURL: inputURL,
                content: localContent,
                diskContent: diskBaseline ?? localContent,
                didWrite: false,
                wasExternallyChanged: false
            )
        }

        return try fileAccess.state.withLock { state in
            var url = state.bindings[id] ?? Self.normalizedFileURL(for: inputURL)
            url = recoverSourceIfBackupWasRemoved(url, id: id, state: &state)

            let coordinator = NSFileCoordinator(filePresenter: filePresenter)
            return try fileAccess.coordinated(
                at: url,
                writing: !reconcileOnly,
                coordinator: coordinator
            ) { coordinatedURL in
                if coordinatedURL != url, SafeSavePath.safeSaveSourceURL(for: coordinatedURL) == url {
                    throw DocumentAccessError.safeSaveInProgress
                }

                let data: Data
                do {
                    data = try Self.readData(at: coordinatedURL)
                } catch {
                    if SafeSavePath.safeSaveBackupURL(for: url) != nil {
                        if reconcileOnly {
                            return DocumentSyncResult(
                                fileURL: url,
                                content: localContent,
                                diskContent: diskBaseline ?? localContent,
                                didWrite: false,
                                wasExternallyChanged: false
                            )
                        }
                        throw DocumentAccessError.safeSaveInProgress
                    }
                    // Never recreate a deleted/moved source at its old path.
                    // A durable local recovery is retained even when closing fails.
                    _ = try? recoveryStore.record(url: url, base: diskBaseline, local: localContent, disk: nil)
                    throw error
                }

                let disk = try? codec.decode(data)
                let base = DocumentTextMerge.utf8Equals(state.written[url], disk)
                    ? state.accepted[url]
                    : (diskBaseline ?? state.accepted[url])
                let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: coordinatedURL) ?? []
                let externallyChanged = !DocumentTextMerge.utf8Equals(disk, base) || !versions.isEmpty

                if reconcileOnly && !externallyChanged {
                    return DocumentSyncResult(
                        fileURL: coordinatedURL,
                        content: localContent,
                        diskContent: disk ?? localContent,
                        didWrite: false,
                        wasExternallyChanged: false
                    )
                }
                if externallyChanged && !allowsReconciliation {
                    throw DocumentAccessError.reconciliationRequired
                }

                var resultURL = coordinatedURL
                var resultContent = localContent
                var preservedFileURLs: [URL] = []

                let merged: String? = base.flatMap { baseline in
                    disk.flatMap { DocumentTextMerge.merge(base: baseline, local: localContent, disk: $0) }
                }
                let cloudData = try versions.map { try Data(contentsOf: $0.url) }
                if externallyChanged && (!DocumentTextMerge.utf8Equals(localContent, base) || !versions.isEmpty) {
                    _ = try recoveryStore.record(
                        url: url,
                        base: base,
                        local: localContent,
                        disk: data,
                        cloudVersions: cloudData
                    )
                }
                for versionData in cloudData {
                    let versionURL = try ExclusiveFilePublisher.preserve(
                        versionData,
                        beside: coordinatedURL,
                        label: "Cloud conflict",
                        stagingPrefix: stagingPrefix
                    )
                    preservedFileURLs.append(versionURL)
                }

                var didWrite = false
                if let merged {
                    resultContent = merged
                    let shouldSkipBlankWrite = protectsBlankOverwrite && Self.isBlankContent(merged)
                    if !DocumentTextMerge.utf8Equals(merged, disk) && !shouldSkipBlankWrite {
                        let encoded = try codec.encode(merged)
                        try codec.write(encoded, coordinatedURL)
                        state.written[url] = merged
                        didWrite = true
                    }
                } else if !DocumentTextMerge.utf8Equals(localContent, disk) {
                    // Automatic Keep Both is non-destructive: the external file
                    // stays at its original path and this document adopts a
                    // fresh conflict copy.
                    let encoded = try codec.encode(localContent)
                    let conflictURL = try ExclusiveFilePublisher.preserve(
                        encoded,
                        beside: coordinatedURL,
                        label: "Conflict",
                        stagingPrefix: stagingPrefix
                    )
                    resultURL = conflictURL
                    preservedFileURLs.insert(coordinatedURL, at: 0)
                    didWrite = true
                }

                for version in versions { version.isResolved = true }

                let normalizedResult = Self.normalizedFileURL(for: resultURL)
                state.bindings[id] = normalizedResult
                state.accepted[normalizedResult] = resultContent
                if didWrite {
                    state.written[normalizedResult] = resultContent
                }

                return DocumentSyncResult(
                    fileURL: resultURL,
                    content: resultContent,
                    diskContent: resultContent,
                    preservedFileURLs: preservedFileURLs,
                    didWrite: didWrite,
                    wasExternallyChanged: externallyChanged
                )
            }
        }
    }

    @discardableResult
    private func recoverSourceIfBackupWasRemoved(
        _ url: URL,
        id: UUID,
        state: inout DocumentFileAccess.State
    ) -> URL {
        let recovered = SafeSavePath.resolvedSourceURL(for: url)
        guard recovered != url else { return url }
        state.bindings[id] = recovered
        state.accepted[recovered] = state.accepted.removeValue(forKey: url)
        state.written[recovered] = state.written.removeValue(forKey: url)
        return recovered
    }

    private static func readData(at url: URL) throws -> Data {
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return fileSize >= 2 * 1024 * 1024
            ? try Data(contentsOf: url, options: .mappedIfSafe)
            : try Data(contentsOf: url)
    }
}
