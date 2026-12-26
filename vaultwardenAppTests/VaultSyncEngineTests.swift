import XCTest
@testable import vaultwardenApp

final class VaultSyncEngineTests: XCTestCase {
    private let itemID = UUID()
    private var session: AuthenticatedSession!
    private var queue: SyncMutationQueue!
    private var service: UploadRecorder!
    private var engine: VaultSyncEngine!

    override func setUp() async throws {
        session = AuthenticatedSession(
            accountID: "test@example.com", serverURL: URL(string: "https://example.com")!,
            tokenReference: "sync-engine-\(UUID().uuidString)"
        )
        queue = SyncMutationQueue()
        service = UploadRecorder()
        engine = VaultSyncEngine(service: service, queue: queue)
    }

    override func tearDown() async throws {
        try await queue.delete(reference: session.tokenReference)
    }

    func testEditMadeDuringUploadIsSentAfterwards() async throws {
        await service.pauseNext()
        try await engine.enqueue(update("First"))
        let flush = startFlush()
        await service.waitUntilPaused()
        try await engine.enqueue(update("Second"))
        await service.resume()
        let result = await flush.value

        XCTAssertEqual(result.completed, 2)
        let uploads = await service.uploads
        XCTAssertEqual(uploads.map(Self.name), ["First", "Second"])
        XCTAssertEqual(try Self.revision(uploads[1]), "2026-01-01T00:00:01.000000Z")
        try await assertQueueIsEmpty()
    }

    func testEditMadeDuringFailedUploadIsKept() async throws {
        await service.pauseNext()
        await service.failNext(status: 503)
        try await engine.enqueue(update("First"))
        let flush = startFlush()
        await service.waitUntilPaused()
        try await engine.enqueue(update("Second"))
        await service.resume()
        let result = await flush.value

        XCTAssertEqual(result.deferred, 1)
        let pending = try await engine.mutations(reference: session.tokenReference)
        XCTAssertEqual(pending.map(Self.name), ["Second"])
    }

    func testEditMadeDuringRejectedUploadIsKept() async throws {
        await service.pauseNext()
        await service.failNext(status: 400)
        try await engine.enqueue(update("First"))
        let flush = startFlush()
        await service.waitUntilPaused()
        try await engine.enqueue(update("Second"))
        await service.resume()
        _ = await flush.value

        let pending = try await engine.mutations(reference: session.tokenReference)
        XCTAssertEqual(pending.map(Self.name), ["Second"])
        XCTAssertEqual(pending.map(\.state), [.pending])
    }

    func testEditMadeWhileItemIsBeingCreatedUpdatesTheCreatedItem() async throws {
        await service.pauseNext()
        try await engine.enqueue(create("First"))
        let flush = startFlush()
        await service.waitUntilPaused()
        try await engine.enqueue(create("Second"))
        await service.resume()
        _ = await flush.value
        try await engine.enqueue(create("Third"))
        _ = await engine.flush(session: session)

        let serverID = await service.createdID
        let uploads = await service.uploads
        XCTAssertEqual(uploads.map(Self.name), ["First", "Second", "Third"])
        XCTAssertEqual(uploads.map(\.method), ["POST", "PUT", "PUT"])
        XCTAssertEqual(uploads.dropFirst().map(\.path), Array(repeating: "api/ciphers/\(serverID)", count: 2))
        if case let .upsertItem(item) = uploads[1].projection {
            XCTAssertEqual(item.id, UUID(uuidString: serverID))
        } else {
            XCTFail("Expected an item projection")
        }
        try await assertQueueIsEmpty()
    }

    func testDeletingAnItemWhileItIsBeingCreatedDeletesTheCreatedItem() async throws {
        await service.pauseNext()
        try await engine.enqueue(create("First"))
        let flush = startFlush()
        await service.waitUntilPaused()
        try await engine.enqueue(action("DELETE", "", .deleteItem(id: itemID)))
        await service.resume()
        _ = await flush.value

        let serverID = await service.createdID
        let uploads = await service.uploads
        XCTAssertEqual(uploads.map(\.path), ["api/ciphers", "api/ciphers/\(serverID)"])
    }

    func testOverlappingFlushesSendEachChangeOnce() async throws {
        await service.pauseNext()
        try await engine.enqueue(create("First"))
        let first = startFlush()
        await service.waitUntilPaused()
        let second = startFlush()
        try await Task.sleep(for: .milliseconds(100))
        await service.resume()
        let completed = await [first.value.completed, second.value.completed]

        XCTAssertEqual(completed.reduce(0, +), 1)
        let uploads = await service.uploads
        XCTAssertEqual(uploads.count, 1)
    }

    func testArchivingDoesNotReplaceAQueuedEdit() async throws {
        try await engine.enqueue(update("Edited"))
        try await engine.enqueue(action("PUT", "/archive", .archiveItem(id: itemID, archivedAt: Date())))
        let result = await engine.flush(session: session)

        XCTAssertEqual(result.completed, 2)
        let paths = await service.uploads.map(\.path)
        XCTAssertEqual(paths, ["api/ciphers/\(entityID)", "api/ciphers/\(entityID)/archive"])
    }

    func testLaterChangeWaitsForDeferredEdit() async throws {
        await service.failNext(status: 503)
        try await engine.enqueue(update("Edited"))
        try await engine.enqueue(action("PUT", "/archive", .archiveItem(id: itemID, archivedAt: Date())))
        let result = await engine.flush(session: session)

        XCTAssertEqual(result.deferred, 1)
        XCTAssertEqual(result.completed, 0)
        let pending = try await engine.pendingCount(reference: session.tokenReference)
        XCTAssertEqual(pending, 2)
    }

    func testDeletingReplacesQueuedEdit() async throws {
        try await engine.enqueue(update("Edited"))
        try await engine.enqueue(action("DELETE", "", .deleteItem(id: itemID)))
        _ = await engine.flush(session: session)

        let methods = await service.uploads.map(\.method)
        XCTAssertEqual(methods, ["DELETE"])
    }

    private var entityID: String { itemID.uuidString.lowercased() }

    private func startFlush() -> Task<SyncFlushResult, Never> {
        let (engine, session) = (engine!, session!)
        return Task { await engine.flush(session: session) }
    }

    private func create(_ name: String) -> PreparedVaultMutation { save(name, method: "POST", path: "api/ciphers") }
    private func update(_ name: String) -> PreparedVaultMutation {
        save(name, method: "PUT", path: "api/ciphers/\(entityID)")
    }

    private func save(_ name: String, method: String, path: String) -> PreparedVaultMutation {
        PreparedVaultMutation(
            accountReference: session.tokenReference, entity: .cipher, entityID: entityID,
            method: method, path: path,
            body: Data(#"{"lastKnownRevisionDate":"2025-01-01T00:00:00.000Z"}"#.utf8),
            projection: .upsertItem(VaultItem(id: itemID, name: name))
        )
    }

    private func action(_ method: String, _ suffix: String, _ projection: VaultMutationProjection) -> PreparedVaultMutation {
        PreparedVaultMutation(
            accountReference: session.tokenReference, entity: .cipher, entityID: entityID,
            method: method, path: "api/ciphers/\(entityID)\(suffix)", projection: projection
        )
    }

    private func assertQueueIsEmpty() async throws {
        let count = try await engine.pendingCount(reference: session.tokenReference)
        XCTAssertEqual(count, 0)
    }

    private static func name(_ mutation: PreparedVaultMutation) -> String? {
        if case let .upsertItem(item) = mutation.projection { return item.name }
        return nil
    }

    private static func revision(_ mutation: PreparedVaultMutation) throws -> String? {
        let body = try XCTUnwrap(mutation.body)
        return (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["lastKnownRevisionDate"] as? String
    }
}

private actor UploadRecorder: VaultMutationService {
    private(set) var uploads: [PreparedVaultMutation] = []
    let createdID = UUID().uuidString.lowercased()
    private var shouldPause = false
    private var failureStatus: Int?
    private var paused: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func pauseNext() { shouldPause = true }
    func failNext(status: Int) { failureStatus = status }

    func waitUntilPaused() async {
        if paused == nil { await withCheckedContinuation { observer = $0 } }
    }

    func resume() {
        paused?.resume()
        paused = nil
    }

    func executeMutation(
        _ mutation: PreparedVaultMutation,
        session: AuthenticatedSession
    ) async throws -> VaultMutationReceipt? {
        uploads.append(mutation)
        let revision = "2026-01-01T00:00:0\(uploads.count).000000Z"
        if shouldPause {
            shouldPause = false
            await withCheckedContinuation {
                paused = $0
                observer?.resume()
                observer = nil
            }
        }
        if let status = failureStatus {
            failureStatus = nil
            throw VaultwardenServiceError.serverRejected(status: status, message: "Test failure")
        }
        guard mutation.method != "DELETE" else { return nil }
        return VaultMutationReceipt(
            id: mutation.isCreate ? createdID : mutation.entityID, revisionDate: revision
        )
    }

    func rebaseMutation(
        _ mutation: PreparedVaultMutation,
        session: AuthenticatedSession
    ) async throws -> PreparedVaultMutation { mutation }
}
