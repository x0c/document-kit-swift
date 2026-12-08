import Foundation
import Synchronization

/// One FIFO lane shared by document persistence operations. Enqueue happens
/// synchronously, so a lifecycle flush cannot overtake an older autosave.
public final class DocumentFileAccess: Sendable {
    public struct State: Sendable {
        public var bindings: [UUID: URL] = [:]
        public var accepted: [URL: String] = [:]
        public var written: [URL: String] = [:]

        public init() {}
    }

    public let state = Mutex(State())
    private let manager: Mutex<FileManager>
    private let queue: DispatchQueue

    public init(
        label: String = "com.x0c.DocumentKit.files",
        manager: sending FileManager = FileManager()
    ) {
        self.manager = Mutex(manager)
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    public func withFileManager<T: Sendable>(_ operation: @Sendable (FileManager) throws -> T) rethrows -> T {
        try manager.withLock { try operation($0) }
    }

    public func sync<T>(_ operation: () throws -> T) rethrows -> T {
        try queue.sync(execute: operation)
    }

    public func enqueue(_ operation: @escaping @Sendable () -> Void) {
        queue.async(execute: operation)
    }

    public func coordinated<T>(
        at url: URL,
        writing: Bool,
        options: NSFileCoordinator.WritingOptions = [],
        coordinator: NSFileCoordinator = NSFileCoordinator(),
        operation: (URL) throws -> T
    ) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        if writing {
            coordinator.coordinate(writingItemAt: url, options: options, error: &coordinationError) { coordinatedURL in
                result = Result { try operation(coordinatedURL) }
            }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
                result = Result { try operation(coordinatedURL) }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}
