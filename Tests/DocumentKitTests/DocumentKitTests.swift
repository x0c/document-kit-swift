import XCTest
import Synchronization
@testable import DocumentKit

final class DocumentKitTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DocumentKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - AutoSaveScheduler

    @MainActor
    func testAutoSaveSchedulerDebouncesAndCancels() async throws {
        let scheduler = AutoSaveScheduler(delay: .milliseconds(60))
        let id = UUID()
        var fired: [Int] = []

        scheduler.schedule(for: id) { fired.append(1) }
        try await Task.sleep(for: .milliseconds(25))
        scheduler.schedule(for: id) { fired.append(2) }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(fired, [2])
        XCTAssertFalse(scheduler.isScheduled(for: id))

        scheduler.schedule(for: id) { fired.append(3) }
        scheduler.cancel(for: id)
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(fired, [2])
    }

    // MARK: - DocumentTextMerge

    func testThreeWayMergeCombinesDisjointEditsAndPreservesCRLF() {
        let base = "line1\r\nline2\r\nline3\r\nline4\r\n"
        let local = "line1-local\r\nline2\r\nline3\r\nline4\r\n"
        let disk = "line1\r\nline2\r\nline3\r\nline4-disk\r\n"

        let merged = DocumentTextMerge.merge(base: base, local: local, disk: disk)
        XCTAssertEqual(merged, "line1-local\r\nline2\r\nline3\r\nline4-disk\r\n")
    }

    func testThreeWayMergeReturnsNilOnOverlappingEdits() {
        let base = "alpha\nbeta\ngamma\n"
        let local = "alpha\nbeta-local\ngamma\n"
        let disk = "alpha\nbeta-disk\ngamma\n"

        XCTAssertNil(DocumentTextMerge.merge(base: base, local: local, disk: disk))
    }

    func testThreeWayMergeRespectsMaxLinesBound() {
        let base = "a\nb\nc\n"
        let local = "a1\nb\nc\n"
        let disk = "a\nb\nc1\n"
        XCTAssertNil(DocumentTextMerge.merge(base: base, local: local, disk: disk, maxLines: 2))
    }

    func testUTF8EqualsDistinguishesNFCAndNFD() {
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        XCTAssertEqual(nfc, nfd) // Swift canonical equivalence
        XCTAssertFalse(DocumentTextMerge.utf8Equals(nfc, nfd))
    }

    // MARK: - SafeSavePath

    func testSafeSavePathRecognizesAndSelfHealsBackup() throws {
        let dir = try makeTempDir()
        let original = dir.appendingPathComponent("note.md")
        let backup = dir.appendingPathComponent("note.md.sb-a1b2c3d4-XyZ123")
        let nonBackup = dir.appendingPathComponent("note.sb-short.md")

        XCTAssertEqual(SafeSavePath.safeSaveSourceURL(for: backup), original)
        XCTAssertNil(SafeSavePath.safeSaveSourceURL(for: nonBackup))

        try Data("new".utf8).write(to: original)
        XCTAssertEqual(SafeSavePath.resolvedSourceURL(for: backup), original)

        try Data("old".utf8).write(to: backup)
        XCTAssertEqual(SafeSavePath.safeSaveBackupURL(for: original), backup)
    }

    // MARK: - ExclusiveFilePublisher

    func testExclusivePublishNeverOverwritesAndNumbersCollisions() throws {
        let dir = try makeTempDir()
        let original = dir.appendingPathComponent("doc.md")
        try Data("orig".utf8).write(to: original)

        let first = try ExclusiveFilePublisher.preserve(Data("c1".utf8), beside: original, label: "Conflict")
        let second = try ExclusiveFilePublisher.preserve(Data("c2".utf8), beside: original, label: "Conflict")

        XCTAssertEqual(first.lastPathComponent, "doc (Conflict).md")
        XCTAssertEqual(second.lastPathComponent, "doc (Conflict) 2.md")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "c1")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "c2")
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "orig")
    }

    // MARK: - DocumentFileObserver

    func testObserverIgnoresAttribOnlyAndNotifiesOnWrite() throws {
        let dir = try makeTempDir()
        let file = dir.appendingPathComponent("watched.md")
        try Data("hello".utf8).write(to: file)

        let events = Mutex<[DocumentFileObserver.Event]>([])
        let writeExpectation = expectation(description: "write observed")
        let fulfilled = Mutex(false)

        let observer = DocumentFileObserver(url: file, moveSettleInterval: 0.05) { event in
            events.withLock { $0.append(event) }
            if event == .changed {
                let shouldFulfill = fulfilled.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if shouldFulfill { writeExpectation.fulfill() }
            }
        }
        defer { observer.stop() }

        // Pure chmod (.attrib) must not fire any event.
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertTrue(events.withLock { $0.isEmpty }, "Pure .attrib event should not trigger observer")

        // Real content write must notify.
        try Data("hello world".utf8).write(to: file, options: .atomic)
        wait(for: [writeExpectation], timeout: 2.0)
    }

    func testObserverResolvesGenuineExternalMove() throws {
        let dir = try makeTempDir()
        let original = dir.appendingPathComponent("a.md")
        let moved = dir.appendingPathComponent("b.md")
        try Data("hello".utf8).write(to: original)

        let moveExpectation = expectation(description: "move observed")
        let movedURL = Mutex<URL?>(nil)
        let observer = DocumentFileObserver(url: original, moveSettleInterval: 0.05) { event in
            if case .moved(let dest) = event {
                let first = movedURL.withLock { existing -> Bool in
                    guard existing == nil else { return false }
                    existing = dest
                    return true
                }
                if first { moveExpectation.fulfill() }
            }
        }
        defer { observer.stop() }

        try FileManager.default.moveItem(at: original, to: moved)
        wait(for: [moveExpectation], timeout: 2.0)
        XCTAssertEqual(movedURL.withLock { $0?.standardizedFileURL.resolvingSymlinksInPath() },
                       moved.standardizedFileURL.resolvingSymlinksInPath())
    }

    // MARK: - CoordinatedDocumentStore

    func testStoreSilentlyReloadsCleanBuffer() throws {
        let dir = try makeTempDir()
        let recoveryDir = dir.appendingPathComponent("recovery", isDirectory: true)
        let file = dir.appendingPathComponent("doc.md")
        try Data("initial\n".utf8).write(to: file)

        let store = CoordinatedDocumentStore(recoveryDirectory: recoveryDir)
        let id = UUID()
        store.registerLoadedDocument(id: id, url: file, content: "initial\n")

        try Data("external\n".utf8).write(to: file, options: .atomic)

        let result = try store.save(
            id: id,
            url: file,
            localContent: "initial\n",
            diskBaseline: "initial\n",
            allowsReconciliation: true,
            reconcileOnly: false
        )
        XCTAssertTrue(result.wasExternallyChanged)
        XCTAssertEqual(result.content, "external\n")
        XCTAssertTrue(result.preservedFileURLs.isEmpty)
    }

    func testStoreAutoMergesDisjointExternalEdits() throws {
        let dir = try makeTempDir()
        let recoveryDir = dir.appendingPathComponent("recovery", isDirectory: true)
        let file = dir.appendingPathComponent("doc.md")
        let base = "top\nmiddle\nbottom\n"
        try Data(base.utf8).write(to: file)

        let store = CoordinatedDocumentStore(recoveryDirectory: recoveryDir)
        let id = UUID()
        store.registerLoadedDocument(id: id, url: file, content: base)

        try Data("top\nmiddle\nbottom-external\n".utf8).write(to: file, options: .atomic)

        let result = try store.save(
            id: id,
            url: file,
            localContent: "top-local\nmiddle\nbottom\n",
            diskBaseline: base,
            allowsReconciliation: true,
            reconcileOnly: false
        )
        XCTAssertEqual(result.content, "top-local\nmiddle\nbottom-external\n")
        XCTAssertEqual(result.fileURL.standardizedFileURL, file.standardizedFileURL)
        XCTAssertTrue(result.preservedFileURLs.isEmpty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "top-local\nmiddle\nbottom-external\n")
    }

    func testStoreKeepsBothOnOverlappingConflictAndWritesRecoveryRecord() throws {
        let dir = try makeTempDir()
        let recoveryDir = dir.appendingPathComponent("recovery", isDirectory: true)
        let file = dir.appendingPathComponent("doc.md")
        let base = "line1\nline2\n"
        try Data(base.utf8).write(to: file)

        let store = CoordinatedDocumentStore(recoveryDirectory: recoveryDir)
        let id = UUID()
        store.registerLoadedDocument(id: id, url: file, content: base)

        try Data("line1\nline2-external\n".utf8).write(to: file, options: .atomic)

        let result = try store.save(
            id: id,
            url: file,
            localContent: "line1\nline2-local\n",
            diskBaseline: base,
            allowsReconciliation: true,
            reconcileOnly: false
        )

        XCTAssertEqual(result.fileURL.lastPathComponent, "doc (Conflict).md")
        XCTAssertEqual(result.content, "line1\nline2-local\n")
        XCTAssertEqual(result.preservedFileURLs.first?.standardizedFileURL, file.standardizedFileURL)
        // Original file stays untouched with external content.
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "line1\nline2-external\n")
        // Conflict copy holds local content.
        XCTAssertEqual(try String(contentsOf: result.fileURL, encoding: .utf8), "line1\nline2-local\n")
        // Recovery JSON was written.
        let recoveryFiles = try FileManager.default.contentsOfDirectory(atPath: recoveryDir.path)
        XCTAssertEqual(recoveryFiles.count, 1)
    }

    func testBackgroundEnqueueThrowsReconciliationRequiredOnExternalChange() throws {
        let dir = try makeTempDir()
        let recoveryDir = dir.appendingPathComponent("recovery", isDirectory: true)
        let file = dir.appendingPathComponent("doc.md")
        try Data("base\n".utf8).write(to: file)

        let store = CoordinatedDocumentStore(recoveryDirectory: recoveryDir)
        let id = UUID()
        store.registerLoadedDocument(id: id, url: file, content: "base\n")

        try Data("external\n".utf8).write(to: file, options: .atomic)

        let exp = expectation(description: "enqueue completed")
        let captured = Mutex<Error?>(nil)
        store.enqueueSave(
            id: id,
            url: file,
            localContent: "local\n",
            diskBaseline: "base\n",
            reconcileOnly: false
        ) { result in
            if case .failure(let error) = result {
                captured.withLock { $0 = error }
            }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)
        XCTAssertEqual(captured.withLock { $0 as? DocumentAccessError }, .reconciliationRequired)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external\n")
    }

    func testMissingSourceDoesNotRecreateAndWritesRecovery() throws {
        let dir = try makeTempDir()
        let recoveryDir = dir.appendingPathComponent("recovery", isDirectory: true)
        let file = dir.appendingPathComponent("deleted.md")
        try Data("base\n".utf8).write(to: file)

        let store = CoordinatedDocumentStore(recoveryDirectory: recoveryDir)
        let id = UUID()
        store.registerLoadedDocument(id: id, url: file, content: "base\n")

        try FileManager.default.removeItem(at: file)

        XCTAssertThrowsError(try store.save(
            id: id,
            url: file,
            localContent: "unsaved\n",
            diskBaseline: "base\n",
            allowsReconciliation: true,
            reconcileOnly: false
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let recoveryFiles = try FileManager.default.contentsOfDirectory(atPath: recoveryDir.path)
        XCTAssertEqual(recoveryFiles.count, 1)
    }

    func testSafeSaveGapThrowsSafeSaveInProgress() throws {
        let dir = try makeTempDir()
        let recoveryDir = dir.appendingPathComponent("recovery", isDirectory: true)
        let file = dir.appendingPathComponent("doc.md")
        let backup = dir.appendingPathComponent("doc.md.sb-a1b2c3d4-tok")
        try Data("base\n".utf8).write(to: file)

        let store = CoordinatedDocumentStore(recoveryDirectory: recoveryDir)
        let id = UUID()
        store.registerLoadedDocument(id: id, url: file, content: "base\n")

        // Simulate writer moving original to .sb-* backup mid-save.
        try FileManager.default.moveItem(at: file, to: backup)

        XCTAssertThrowsError(try store.save(
            id: id,
            url: file,
            localContent: "local\n",
            diskBaseline: "base\n",
            allowsReconciliation: true,
            reconcileOnly: false
        )) { error in
            XCTAssertEqual(error as? DocumentAccessError, .safeSaveInProgress)
        }
    }
}
