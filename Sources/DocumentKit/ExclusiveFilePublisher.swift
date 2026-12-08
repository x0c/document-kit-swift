import Foundation
import Darwin

/// Publishes complete files at fresh names without ever overwriting an existing
/// file. Used for first saves, conflict copies, cloud conflict versions, and
/// coordinated duplicates.
public enum ExclusiveFilePublisher {
    /// Publishes `data` at a fresh name in `directory` without ever overwriting
    /// an existing file. Collisions advance to numbered siblings (`name 2.ext`,
    /// `name 3.ext`, ...), leaving all existing files intact.
    public static func exclusivePublish(
        data: Data,
        named fileName: String,
        in directory: URL,
        stagingPrefix: String = "documentkit-staging",
        fileManager: FileManager = FileManager(),
        exclusiveRenameOverride: ((URL, URL) throws -> Void)? = nil
    ) throws -> URL {
        try publishStagedFile(
            named: fileName,
            in: directory,
            stagingPrefix: stagingPrefix,
            fileManager: fileManager,
            exclusiveRenameOverride: exclusiveRenameOverride
        ) { stagingURL in
            try data.write(to: stagingURL, options: .withoutOverwriting)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stagingURL.path)
        }
    }

    /// Writes a sibling copy named `<base> (<label>).<ext>` beside `url`
    /// without ever overwriting an existing file.
    public static func preserve(
        _ data: Data,
        beside url: URL,
        label: String,
        stagingPrefix: String = "documentkit-staging",
        fileManager: FileManager = FileManager()
    ) throws -> URL {
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        let name = "\(base) (\(label))" + (ext.isEmpty ? "" : ".\(ext)")
        return try exclusivePublish(
            data: data,
            named: name,
            in: url.deletingLastPathComponent(),
            stagingPrefix: stagingPrefix,
            fileManager: fileManager
        )
    }

    public static func publishStagedFile(
        named fileName: String,
        in directory: URL,
        stagingPrefix: String = "documentkit-staging",
        fileManager: FileManager = FileManager(),
        exclusiveRenameOverride: ((URL, URL) throws -> Void)? = nil,
        write: (URL) throws -> Void
    ) throws -> URL {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let stagingURL = directory.appendingPathComponent(".\(stagingPrefix)-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: stagingURL) }
        try write(stagingURL)

        return try publishFile(named: fileName, in: directory) { destination in
            try publishExclusiveStaging(
                from: stagingURL,
                to: destination,
                fileManager: fileManager,
                exclusiveRenameOverride: exclusiveRenameOverride
            )
        }
    }

    /// Claims one candidate name with an atomic exclusive primitive: hard link
    /// first, then same-directory `renamex_np(..., RENAME_EXCL)`. Collisions
    /// surface as file-exists; anything else fails closed.
    public static func publishExclusiveStaging(
        from stagingURL: URL,
        to destination: URL,
        fileManager: FileManager = FileManager(),
        exclusiveRenameOverride: ((URL, URL) throws -> Void)? = nil
    ) throws {
        do {
            try fileManager.linkItem(at: stagingURL, to: destination)
            return
        } catch {
            if isFileExistsError(error) || !isUnsupportedHardLinkError(error) {
                throw error
            }
        }
        if let exclusiveRenameOverride {
            try exclusiveRenameOverride(stagingURL, destination)
        } else {
            try nativeExclusiveRename(stagingURL, destination)
        }
    }

    public static func nativeExclusiveRename(_ srcURL: URL, _ dstURL: URL) throws {
        var syscallResult: Int32 = -1
        var capturedErrno: Int32 = EINVAL
        srcURL.path.withCString { srcPtr in
            dstURL.path.withCString { dstPtr in
                errno = 0
                syscallResult = renamex_np(srcPtr, dstPtr, UInt32(RENAME_EXCL))
                capturedErrno = errno
            }
        }
        if syscallResult == 0 {
            return
        }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(capturedErrno),
            userInfo: [NSFilePathErrorKey: dstURL.path]
        )
    }

    private static func publishFile(
        named fileName: String,
        in directory: URL,
        publish: (URL) throws -> Void
    ) throws -> URL {
        let candidateURL = directory.appendingPathComponent(fileName)
        let ext = candidateURL.pathExtension
        let stem = candidateURL.deletingPathExtension().lastPathComponent

        var attempt = 1
        while true {
            let name: String
            if attempt == 1 {
                name = fileName
            } else if ext.isEmpty {
                name = "\(stem) \(attempt)"
            } else {
                name = "\(stem) \(attempt).\(ext)"
            }
            let destination = directory.appendingPathComponent(name)
            do {
                try publish(destination)
                return destination
            } catch {
                guard isFileExistsError(error) else { throw error }
                attempt += 1
            }
        }
    }

    public static func isFileExistsError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileWriteFileExists.rawValue {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EEXIST) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EEXIST) {
            return true
        }
        return false
    }

    public static func isUnsupportedHardLinkError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain
            && (nsError.code == Int(ENOTSUP) || nsError.code == Int(EOPNOTSUPP) || nsError.code == Int(EPERM)) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain
            && (underlying.code == Int(ENOTSUP) || underlying.code == Int(EOPNOTSUPP) || underlying.code == Int(EPERM)) {
            return true
        }
        return false
    }
}
