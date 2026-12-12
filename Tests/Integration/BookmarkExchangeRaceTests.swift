import XCTest
@testable import Sui_Manga

nonisolated final class BookmarkExchangeRaceTests: XCTestCase {
    @MainActor private func fixture() throws -> (URL, BookMetadata) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let book = BookMetadata(title: "Bookmark race", cover: nil, folder: "book", lastAccess: .now, syncId: "race")
        let root = directory.appendingPathComponent("book")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (directory, book)
    }

    @MainActor private func save(_ page: Int, book: BookMetadata, directory: URL) throws {
        try BookStorage.save(Bookmark(chapterIndex: page, progress: 0, characterCount: page,
            lastModified: Date(timeIntervalSince1970: 1_800_000_000 + Double(page))),
            inside: directory.appendingPathComponent(book.folder!), as: FileNames.bookmark)
    }

    @MainActor private func legacyVolume(_ title: String, page: Int, in directory: URL) throws -> BookMetadata {
        let book = BookMetadata(title: title, cover: nil, folder: title, lastAccess: .now, syncId: "1")
        let root = directory.appendingPathComponent(title)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        try save(page, book: book, directory: directory)
        return book
    }

    @MainActor func testLegacyCollisionFiltersPendingAndCachedShardsBeforeShelfLoadAndAfterRestart() async throws {
        let (directory, other) = try fixture(), kv = BookmarkRaceKV()
        let journals = directory.appendingPathComponent(".journals")
        let store = ReadingPositionRepository(directory: journals, device: ReadingDevice(id: "fixture", name: "Fixture"))
        let exchange = HttpSyncBatchState(booksDirectory: directory, positions: store)
        let first = try legacyVolume("青い空 1", page: 11, in: directory)
        _ = try await exchange.publishMaps(transport: kv, scope: "account")
        let singleton = try await kv.uploadedEntries()
        XCTAssertEqual(singleton["1"]?.value?.chapterIndex, 11, "a lone persisted ID must stay authoritative")

        try save(12, book: first, directory: directory)
        exchange.queueBookmark(book: first)
        try save(7, book: other, directory: directory)
        exchange.queueBookmark(book: other)
        let second = try legacyVolume("赤い海 1", page: 23, in: directory)
        _ = try await exchange.syncMaps(transport: kv, scope: "account")
        let uploaded = try await kv.uploadedEntries()
        XCTAssertNil(uploaded["1"])
        XCTAssertEqual(uploaded["1_f3102cb9547218bf"]?.value?.chapterIndex, 12)
        XCTAssertEqual(uploaded["1_ca560d0e7d0b248b"]?.value?.chapterIndex, 23)
        XCTAssertEqual(uploaded["race"]?.value?.chapterIndex, 7)
        XCTAssertFalse(exchange.hasPending)

        // Simulate a crash between the shelf's two metadata writes, with a delayed
        // page turn still queued for "1". A fresh launch must finish the split.
        let migrated = separatingLegacySyncIds([first, second]).books[0]
        try BookStorage.save(migrated, inside: directory.appendingPathComponent(first.folder!), as: FileNames.metadata)
        exchange.queueBookmark(book: first)
        let reopened = ReadingPositionRepository(directory: journals, device: store.device)
        let fresh = HttpSyncBatchState(booksDirectory: directory, positions: reopened)
        _ = try await fresh.publishMaps(transport: kv, scope: "account")
        let republished = try await kv.uploadedEntries()
        XCTAssertNil(republished["1"])
        XCTAssertEqual(Set(republished.keys), Set(uploaded.keys))
        XCTAssertEqual(republished["1_ca560d0e7d0b248b"]?.value?.chapterIndex, 23)
        XCTAssertEqual(separatingLegacySyncIds([second], quarantined: reopened.ambiguousIDs).books[0].syncId, "1")
        XCTAssertFalse(fresh.hasPending)
    }

    @MainActor func testHistoryBeforeShelfLoadPreservesAmbiguousJournalWithoutUploadingIt() async throws {
        let (directory, other) = try fixture(), kv = BookmarkRaceKV()
        let store = ReadingPositionRepository(directory: directory.appendingPathComponent(".journals"),
                                              device: ReadingDevice(id: "fixture", name: "Fixture"))
        let first = try legacyVolume("青い空 1", page: 11, in: directory)
        _ = try legacyVolume("赤い海 1", page: 23, in: directory)
        for book in [first, other] {
            let root = directory.appendingPathComponent(book.folder!)
            let session = store.open(bookId: book.syncId!, root: root)
            let event = try XCTUnwrap(session.navigate(bookmark: Bookmark(chapterIndex: 12, progress: 0.1,
                characterCount: 12, lastModified: Date(timeIntervalSince1970: 1_800_000_012))))
            XCTAssertNotNil(store.record(root: root, event: event))
        }
        XCTAssertEqual(Set(store.ownHistories().keys), ["1", "race"])
        let original = ReadingPositionRepository.journalURL("1", in: store.directory)
        let bytes = try Data(contentsOf: original)
        let lane = HttpReadingPositionLane(store: store, booksDirectory: directory)
        let result = await lane.run(transport: kv, listing: [:], scope: "account")
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(result.published, ["race"])
        XCTAssertNil(store.export(bookId: "1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: store.directory.appendingPathComponent("ambiguous/1.json")), bytes)
        let reopened = ReadingPositionRepository(directory: store.directory, device: store.device)
        XCTAssertEqual(Set(reopened.ownHistories().keys), ["race"])
        XCTAssertTrue(reopened.ambiguousKeys(excluding: ["1"]).isEmpty, "an active server ID must remain usable")
    }

    @MainActor func testSaveDuringSuspendedScanStaysPendingUntilItsExactPageIsUploaded() async throws {
        let (directory, book) = try fixture(), gate = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let exchange = HttpSyncBatchState(booksDirectory: directory, scanLibrary: { directory in
            let snapshot = await HttpSyncLocalLibrary.scan(booksDirectory: directory)
            await gate.pauseOnce()
            return snapshot
        })
        try save(1, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        let running = Task { try await exchange.syncMaps(transport: kv, scope: "account") }
        await gate.waitUntilPaused()
        try save(2, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        await gate.release()
        _ = try await running.value
        XCTAssertTrue(exchange.hasPending, "the newer mutation was absent from this upload")
        let first = try await kv.uploadedPage()
        XCTAssertEqual(first, 1)
        _ = try await exchange.syncMaps(transport: kv, scope: "account")
        XCTAssertFalse(exchange.hasPending)
        let final = try await kv.uploadedPage()
        XCTAssertEqual(final, 2)
        let reopened = HttpSyncBatchState(booksDirectory: directory)
        XCTAssertFalse(reopened.hasPending)
    }

    @MainActor func testAccountSwitchDuringRemoteMapGetCannotApplyOrAcknowledgeOldAccount() async throws {
        let (directory, book) = try fixture(), gate = BookmarkRaceGate(), kv = BookmarkRaceKV()
        try save(1, book: book, directory: directory)
        let exchange = HttpSyncBatchState(booksDirectory: directory)
        exchange.queueBookmark(book: book)
        let pending = exchange.pendingGeneration
        await kv.suspendGet(gate)
        var current = true
        let running = Task { try await exchange.syncMaps(transport: kv, scope: "old", stillCurrent: { current }) }
        await gate.waitUntilPaused()
        current = false
        await gate.release()
        do { _ = try await running.value; XCTFail("old-account exchange completed") }
        catch is CancellationError { }
        XCTAssertEqual(exchange.pendingGeneration, pending)
        XCTAssertEqual(BookStorage.loadBookmark(root: directory.appendingPathComponent("book"))?.chapterIndex, 1)
        let writes = await kv.writes
        XCTAssertTrue(writes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".http_sync_exchange_cache.json").path))
        _ = try await exchange.syncMaps(transport: BookmarkRaceKV(), scope: "new")
        XCTAssertFalse(exchange.hasPending)
    }

    @MainActor func testAccountSwitchDuringUploadLeavesOutboxUnacknowledged() async throws {
        let (directory, book) = try fixture(), gate = BookmarkRaceGate(), kv = BookmarkRaceKV()
        try save(1, book: book, directory: directory)
        let exchange = HttpSyncBatchState(booksDirectory: directory)
        exchange.queueBookmark(book: book)
        let pending = exchange.pendingGeneration
        await kv.suspendPut(gate)
        var current = true
        let running = Task { try await exchange.syncMaps(transport: kv, scope: "old", stillCurrent: { current }) }
        await gate.waitUntilPaused()
        current = false
        await gate.release()
        do { _ = try await running.value; XCTFail("old-account upload acknowledged") }
        catch is CancellationError { }
        XCTAssertEqual(exchange.pendingGeneration, pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".http_sync_exchange_cache.json").path))
    }

    @MainActor func testReaderOpenFinishesAfterMapsWhileCloseStillWaitsForHistory() async throws {
        let (directory, book) = try fixture(), history = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let suite = "ReaderOpenMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "reader-open-fixture"
        XCTAssertTrue(settings.isConfigured)
        let exchange = HttpSyncBatchState(booksDirectory: directory)
        try save(1, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        var historyRuns = 0
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv },
            positionHistoryExchange: { _, _, _, _ in historyRuns += 1; await history.pauseOnce() }, pollCompanionLanes: false)
        manager.suspendPolling()
        let started = ProcessInfo.processInfo.systemUptime
        await manager.syncBookmarksBeforeReading(book: book)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1,
            "completed maps must not spend the 1.5-second reader budget waiting for histories")
        await history.waitUntilPaused()
        XCTAssertFalse(exchange.hasPending, "the map upload already acknowledged the final turn")
        var flushed = false
        let flush = Task { await manager.flushBookmarkSync(); flushed = true }
        for _ in 0..<5 { await Task.yield() }
        XCTAssertFalse(flushed, "closing must keep its lease while that turn's history is in flight")
        await history.release()
        await flush.value
        XCTAssertTrue(flushed)
        XCTAssertEqual(historyRuns, 1, "opening and closing join the same coalesced flight")
    }

    @MainActor func testTurnAfterMapsFinishGetsAnotherCompleteCloseExchange() async throws {
        let (directory, book) = try fixture(), history = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let suite = "ReaderCloseMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "reader-close-fixture"
        XCTAssertTrue(settings.isConfigured)
        let exchange = HttpSyncBatchState(booksDirectory: directory)
        try save(1, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        var historyRuns = 0
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv },
            positionHistoryExchange: { _, _, _, _ in historyRuns += 1; await history.pauseOnce() }, pollCompanionLanes: false)
        manager.suspendPolling()
        await manager.syncBookmarksBeforeReading(book: book)
        await history.waitUntilPaused()
        try save(2, book: book, directory: directory)
        manager.onPageTurnPersisted(book: book)
        var flushed = false
        let flush = Task { await manager.flushBookmarkSync(); flushed = true }
        for _ in 0..<5 { await Task.yield() }
        XCTAssertFalse(flushed)
        await history.release()
        await flush.value
        XCTAssertFalse(exchange.hasPending)
        let page = try await kv.uploadedPage()
        XCTAssertEqual(page, 2, "a turn after the joined flight's map snapshot must reach the server before close")
        XCTAssertEqual(historyRuns, 2, "the follow-up map upload must also complete its position history lane")
    }

    @MainActor func testSlowMapReturnsWithinOpeningBudgetAndAppliesItsLateBookmark() async throws {
        let (directory, book) = try fixture(), maps = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let suite = "ReaderSlowMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "reader-slow-map-fixture"
        XCTAssertTrue(settings.isConfigured)
        try save(1, book: book, directory: directory)
        let remote = Bookmark(chapterIndex: 5, progress: 0, characterCount: 5,
            lastModified: Date(timeIntervalSince1970: 1_800_000_005)).toBlob()
        try await kv.setRemoteBookmark(remote)
        await kv.suspendGet(maps)
        let exchange = HttpSyncBatchState(booksDirectory: directory)
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv },
            positionHistoryExchange: { _, _, _, _ in }, pollCompanionLanes: false)
        manager.suspendPolling()
        let started = ProcessInfo.processInfo.systemUptime
        let opening = Task { await manager.syncBookmarksBeforeReading(book: book) }
        await maps.waitUntilPaused()
        await opening.value
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertGreaterThanOrEqual(elapsed, 1.4, "the request is deliberately still suspended")
        XCTAssertLessThan(elapsed, 2.5, "an unavailable map must not hold opening beyond its 1.5-second budget")
        let root = directory.appendingPathComponent(book.folder!)
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, 1)
        let applied = expectation(forNotification: .httpSyncBookmarkApplied, object: nil) { note in
            note.userInfo?["syncId"] as? String == "race"
        }
        await maps.release()
        await fulfillment(of: [applied], timeout: 3)
        await manager.flushBookmarkSync()
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, 5,
            "the bounded open must leave its late refresh alive and announce the remote winner")
    }

    @MainActor func testSecondOpenJoinsReadyMapsWithoutStartingAnotherExchange() async throws {
        let (directory, book) = try fixture(), history = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let suite = "ReaderJoinMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "reader-join-map-fixture"
        XCTAssertTrue(settings.isConfigured)
        try save(1, book: book, directory: directory)
        let exchange = HttpSyncBatchState(booksDirectory: directory)
        exchange.queueBookmark(book: book)
        var historyRuns = 0
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv },
            positionHistoryExchange: { _, _, _, _ in historyRuns += 1; await history.pauseOnce() }, pollCompanionLanes: false)
        manager.suspendPolling()
        await manager.syncBookmarksBeforeReading(book: book)
        await history.waitUntilPaused()
        let requestsBefore = await kv.requestCounts()
        let started = ProcessInfo.processInfo.systemUptime
        await manager.syncBookmarksBeforeReading(book: book)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1,
            "a second open must consume the completed map signal without waiting on history")
        let requestsAfter = await kv.requestCounts()
        XCTAssertEqual(requestsAfter.lists, requestsBefore.lists)
        XCTAssertEqual(requestsAfter.gets, requestsBefore.gets)
        XCTAssertEqual(requestsAfter.writes, requestsBefore.writes)
        XCTAssertEqual(historyRuns, 1)
        await history.release()
        await manager.flushBookmarkSync()
    }
}

private actor BookmarkRaceGate {
    private var paused = false
    private var used = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func pauseOnce() async {
        guard !used else { return }; used = true; paused = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            for waiter in waiters { waiter.resume() }; waiters = []
        }
    }
    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor BookmarkRaceKV: HttpSyncKvTransport {
    var bodies: [String: Data] = [httpSyncBooksMapKey: Data("{}".utf8), httpSyncBookmarksMapPrefix + "remote.json": Data("{}".utf8)]
    var writes: [String] = []
    private var lists = 0
    private var gets = 0
    private var getGate: BookmarkRaceGate?
    private var putGate: BookmarkRaceGate?
    func suspendGet(_ gate: BookmarkRaceGate) { getGate = gate }
    func suspendPut(_ gate: BookmarkRaceGate) { putGate = gate }
    func requestCounts() -> (lists: Int, gets: Int, writes: Int) { (lists, gets, writes.count) }
    func setRemoteBookmark(_ bookmark: HttpSyncBookmarkBlob) throws {
        let entry = HttpSyncBookmarkMapEntry(etag: "remote-position", lastModified: bookmark.lastModified, value: bookmark)
        bodies[httpSyncBookmarksMapPrefix + "remote.json"] = try JSONEncoder().encode(["race": entry])
    }
    func uploadedEntries() throws -> [String: HttpSyncBookmarkMapEntry] {
        guard let key = writes.last(where: { $0.hasPrefix(httpSyncBookmarksMapPrefix) }), let data = bodies[key] else { return [:] }
        return try JSONDecoder().decode([String: HttpSyncBookmarkMapEntry].self, from: data)
    }
    func uploadedPage() throws -> Int? { try uploadedEntries()["race"]?.value?.chapterIndex }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        if let gate = putGate { putGate = nil; await gate.pauseOnce() }
        bodies[key] = body; writes.append(key)
        return .init(key: key, lastModified: "2026-11-08T00:00:00Z", etag: "write-\(writes.count)", size: body.count)
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        gets += 1
        if let gate = getGate { getGate = nil; await gate.pauseOnce() }
        return bodies[key].map { .init(body: $0, contentType: "application/json", lastModified: "", etag: "etag-\(key)") }
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL))
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        lists += 1
        return .init(keys: bodies.map { .init(key: $0.key, lastModified: "", etag: "etag-\($0.key)", size: $0.value.count) })
    }
    func delete(key: String) async throws { bodies[key] = nil }
}
