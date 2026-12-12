import CryptoKit
import Foundation

@MainActor
final class ReadingPositionSession {
    let initialBookmark: Bookmark?
    let bookId: String
    private let device: ReadingDevice
    private let originId: String
    private let sessionId = UUID().uuidString.lowercased()
    private let nextSequence: () -> Int64
    private var previous: ReadingPosition
    private var parent: String?
    private var stamp: Double
    private var seen: [String: Int64]

    init(bookId: String, initialBookmark: Bookmark?, device: ReadingDevice, origin: String,
         state: ReadingPositionState, winner: ReadingPositionEvent?, nextSequence: @escaping () -> Int64) {
        self.bookId = bookId; self.initialBookmark = initialBookmark; self.device = device
        originId = origin; self.nextSequence = nextSequence
        previous = initialBookmark.map(ReadingPosition.init) ?? ReadingPosition(chapterIndex: 0, progress: 0, characterCount: 0)
        parent = winner?.id
        stamp = initialBookmark?.lastModified?.timeIntervalSinceReferenceDate ?? 0
        seen = ReadingPositionProtocol.boundedFrontier(state.frontier, ownOrigin: origin,
            winnerOrigin: winner?.originId, heads: state.heads)
    }
    func navigate(bookmark: Bookmark, action: String = "pageTurn") -> ReadingPositionEvent? {
        let position = ReadingPosition(bookmark)
        guard position.isValid, !position.samePlace(as: previous), let date = bookmark.lastModified,
              abs(date.timeIntervalSinceReferenceDate) <= 1e12 else { return nil }
        let time = date.timeIntervalSinceReferenceDate, number = nextSequence()
        let compatibility = ReadingPositionProtocol.nextTimestamp(action: time, previous: stamp)
        let event = ReadingPositionEvent(id: UUID().uuidString.lowercased(), deviceId: device.id, deviceName: device.name,
            originId: originId, sequence: number, sessionId: sessionId, action: action, from: previous,
            position: position, occurredAt: time, compatibilityAt: compatibility, basedOn: parent,
            seen: seen, missingTimestamp: false, bookId: bookId)
        previous = position; parent = event.id; stamp = compatibility; seen[originId] = number
        return event
    }
    fileprivate func adoptSamePlace(_ state: ReadingPositionState, winner: ReadingPositionEvent?) {
        guard let winner, winner.originId != originId,
              (seen[winner.originId] ?? 0) < winner.sequence, winner.position.samePlace(as: previous) else { return }
        seen = seen.filter { !$0.key.hasPrefix("legacy-") || state.heads[$0.key] != nil }
        seen[winner.originId] = winner.sequence
        seen = ReadingPositionProtocol.boundedFrontier(seen, ownOrigin: originId,
            winnerOrigin: winner.originId, heads: state.heads)
        parent = winner.id; stamp = max(stamp, winner.compatibilityAt)
    }
}

@MainActor
private final class WeakPositionSession {
    weak var value: ReadingPositionSession?
    init(_ value: ReadingPositionSession) { self.value = value }
}

/// Durable own-writer journals live outside book payloads. Journal commit precedes the released
/// bookmark projection, so a crash cannot erase the navigation that produced that projection.
@MainActor
final class ReadingPositionRepository {
    static let shared = ReadingPositionRepository()
    let directory: URL
    let device: ReadingDevice
    private var origin: String
    private var sequence: Int64 = 0
    private var sessions: [String: [WeakPositionSession]] = [:]
    private var cached: [String: ReadingPositionState] = [:]
    private var cachedWinners: [String: ReadingPositionEvent] = [:]
    private var cachedStamps: [String: FileStamp] = [:]
    private var ownIndex: [String: Set<String>]?
    private var revisions: [String: UInt64] = [:]
    private(set) var indexGeneration = 0
    // Journal bytes are local storage. Sorting thousands of causal-frontier keys here made
    // each durable page turn exceed a frame; the HTTP export keeps its canonical encoder.
    private let encoder = JSONEncoder()
    private var journalFragments = JournalFragments()

    init(directory: URL? = nil, device: ReadingDevice? = nil) {
        self.directory = directory ?? ((try? BookStorage.getAppDirectory()) ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("reading-positions", isDirectory: true)
        self.device = device ?? .current
        struct Identity: Codable { var deviceId: String; var origin: String }
        let file = self.directory.appendingPathComponent("origin.json")
        if let data = try? Data(contentsOf: file), let stored = try? JSONDecoder().decode(Identity.self, from: data),
           stored.deviceId == self.device.id, UUID(uuidString: stored.origin) != nil { origin = stored.origin }
        else {
            origin = UUID().uuidString.lowercased()
            try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(Identity(deviceId: self.device.id, origin: origin)) { try? data.write(to: file, options: .atomic) }
        }
    }
    // The old journal cannot be assigned to either book. Its recovery copy also
    // marks the old map key across restarts, even when only a queued bookmark existed.
    private var ambiguousDirectory: URL { directory.appendingPathComponent("ambiguous", isDirectory: true) }
    private(set) lazy var ambiguousIDs: Set<String> = {
        let files = (try? FileManager.default.contentsOfDirectory(at: ambiguousDirectory, includingPropertiesForKeys: nil)) ?? []
        return Set(files.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent })
    }()

    func quarantineCollisions(_ ids: Set<String>) throws {
        let files = FileManager.default
        for id in ids {
            guard ReadingPositionProtocol.validID(id) else { throw ReadingPositionProtocolError.invalidJournal }
            let original = fileURL(id)
            let target = ambiguousDirectory.appendingPathComponent(id + ".json")
            try files.createDirectory(at: ambiguousDirectory, withIntermediateDirectories: true)
            if files.fileExists(atPath: original.path) {
                let backup = files.fileExists(atPath: target.path) ? target.appendingPathExtension(UUID().uuidString) : target
                try files.moveItem(at: original, to: backup)
            } else if !files.fileExists(atPath: target.path) {
                try Data().write(to: target, options: .atomic)
            } else { continue }
            ambiguousIDs.insert(id)
            cached[id] = nil; cachedWinners[id] = nil; cachedStamps[id] = nil
            ownIndex?[id] = nil; sessions[id] = nil
            journalFragments.discard(bookId: id)
            indexGeneration += 1
        }
    }

    func ambiguousKeys<S: Sequence>(excluding active: S) -> Set<String> where S.Element == String {
        ambiguousIDs.isEmpty ? [] : ambiguousIDs.subtracting(active)
    }

    func open(bookId: String, root: URL) -> ReadingPositionSession {
        let state = observing(bookId: bookId, root: root)
        let winner = (try? persist(state, root: root)) ?? state.winner
        sequence = max(sequence, state.heads[origin]?.sequence ?? 0)
        let session = ReadingPositionSession(bookId: bookId, initialBookmark: winner?.bookmark ?? BookStorage.loadBookmark(root: root),
            device: device, origin: origin, state: state, winner: winner,
            nextSequence: { [unowned self] in self.sequence += 1; return self.sequence })
        sessions[bookId, default: []].removeAll { $0.value == nil }
        sessions[bookId, default: []].append(WeakPositionSession(session))
        return session
    }
    @discardableResult
    func record(root: URL, event: ReadingPositionEvent) -> Bookmark? {
        do {
            let state = observing(bookId: event.bookId, root: root)
            let merged = try state.merging([event], ownPending: [event.id])
            return try persist(merged, root: root)?.bookmark
        } catch { return nil }
    }
    /// Ingest resolved map/TTU projections without assigning a new timestamp to the import.
    @discardableResult
    func saveLegacy(bookId: String, root: URL, bookmark: Bookmark) -> Bookmark? {
        var state = observing(bookId: bookId, root: root)
        let time = bookmark.lastModified?.timeIntervalSinceReferenceDate ?? 0
        let old = state.winner
        // A corrupt imported time cannot be ordered (and would trap the millisecond conversion).
        if abs(time) <= 1e12, old == nil || ReadingPositionProtocol.wireMillis(time) > ReadingPositionProtocol.wireMillis(old!.compatibilityAt) ||
            (ReadingPositionProtocol.wireMillis(time) == ReadingPositionProtocol.wireMillis(old!.compatibilityAt) && !sameBookmark(bookmark, old!.bookmark)) {
            state = Self.importing(bookmark, into: state)
        }
        return (try? persist(state, root: root))?.bookmark ?? state.winner?.bookmark
    }
    func observe(bookId: String, root: URL) {
        let state = observing(bookId: bookId, root: root)
        _ = try? persist(state, root: root)
    }
    /// A user-requested TTU import is a new deliberate navigation, even when the remote file
    /// is older. Automatic imports retain the remote timestamp through saveLegacy instead.
    @discardableResult
    func importExplicit(bookId: String, root: URL, bookmark: Bookmark) -> Bookmark? {
        let session = open(bookId: bookId, root: root)
        let requested = Bookmark(chapterIndex: bookmark.chapterIndex, progress: bookmark.progress,
            characterCount: bookmark.characterCount, lastModified: .now)
        guard let event = session.navigate(bookmark: requested, action: "ttuImport") else { return session.initialBookmark }
        return record(root: root, event: event)
    }
    @discardableResult
    func merge(_ journal: ReadingPositionJournal, root: URL?) throws -> Bool {
        var incoming = Dictionary((journal.events + journal.heads).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values.map { $0 }
        incoming.sort(by: ReadingPositionEvent.ordered)
        guard journal.version == 1, ReadingPositionProtocol.validID(journal.bookId), incoming.count <= 512,
              incoming.allSatisfy({ $0.deviceId == journal.deviceId && $0.bookId == journal.bookId && $0.isValid }) else {
            throw ReadingPositionProtocolError.invalidJournal
        }
        let old = root.flatMap { BookStorage.loadBookmark(root: $0) }.map(ReadingPosition.init)
        let state = root.map { observing(bookId: journal.bookId, root: $0) } ?? read(journal.bookId)
        let merged = try state.merging(incoming)
        if let winner = try persist(merged, root: root) {
            return root != nil && (old == nil || !winner.position.samePlace(as: old!))
        }
        return false
    }

    /// Remote histories can contain hundreds of events and large causal frontiers. Prepare
    /// their validation, merge, winner and serialized bytes away from the scrolling UI, then
    /// commit only if no local navigation or replacement changed the snapshot while suspended.
    func mergeRemote(body: Data, bookId: String, writer: String, root: URL?,
                     stillCurrent: @MainActor () -> Bool = { true },
                     beforeCommit: @MainActor () async -> Void = {}) async throws -> Bool {
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard stillCurrent() else { throw CancellationError() }
            let state = try await remoteState(bookId: bookId, stillCurrent: stillCurrent)
            let revision = revisions[bookId] ?? 0, generation = indexGeneration
            let bookmark = root.flatMap { BookStorage.loadBookmark(root: $0) }
            let identity = root.flatMap(FileStamp.identity), journal = fileURL(bookId), stamp = FileStamp.read(journal)
            let prepared = try await RemoteMerge.prepare(body: body, bookId: bookId, writer: writer,
                                                         state: state, bookmark: bookmark,
                                                         knownJournal: stamp != nil && cachedStamps[bookId] == stamp, ownDevice: device.id)
            await beforeCommit()
            try Task.checkCancellation()
            guard stillCurrent() else { throw CancellationError() }
            // A removed/reimported root belongs to another library snapshot. The next poll
            // resolves its current identity; this pass must never recreate it.
            guard root.flatMap(FileStamp.identity) == identity else { throw CancellationError() }
            guard indexGeneration == generation, (revisions[bookId] ?? 0) == revision,
                  root.flatMap({ BookStorage.loadBookmark(root: $0) }) == bookmark else { continue }
            guard FileStamp.read(journal) == stamp else {
                cached[bookId] = nil; cachedWinners[bookId] = nil; cachedStamps[bookId] = nil
                continue
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if prepared.writeJournal { try prepared.body.write(to: journal, options: .atomic) }
            cached[bookId] = prepared.state
            cachedWinners[bookId] = prepared.winner
            cachedStamps[bookId] = FileStamp.read(journal)
            revisions[bookId, default: 0] &+= 1
            if ownIndex != nil { ownIndex?[bookId] = prepared.ownHistory ? prepared.state.pending : nil }
            if let root, identity != nil, let bytes = prepared.bookmarkBody {
                try bytes.write(to: root.appendingPathComponent(FileNames.bookmark), options: .atomic)
            }
            sessions[bookId]?.removeAll { $0.value == nil }
            for session in sessions[bookId] ?? [] { session.value?.adoptSamePlace(prepared.state, winner: prepared.winner) }
            return root != nil && prepared.moved
        }
        // Continuous navigation can keep invalidating preparation. Leave the listing
        // unacknowledged and let the next poll retry instead of monopolizing this lane.
        throw CancellationError()
    }

    @concurrent nonisolated static func remoteDigest(_ body: Data) async -> String { digest(body) }

    /// Cold launches must not decode the entire journal directory while the five-second lane
    /// is on the main actor. Local writes during this read are overlaid from their newer cache.
    func prepareForSync(stillCurrent: @MainActor () -> Bool = { true }) async throws {
        try Task.checkCancellation()
        guard stillCurrent() else { throw CancellationError() }
        preparing: while ownIndex == nil {
            let generation = indexGeneration, captured = revisions
            let loaded = await DiskHistory.all(in: directory, ownDevice: device.id)
            try Task.checkCancellation()
            guard stillCurrent() else { throw CancellationError() }
            guard generation == indexGeneration else { continue }
            guard ownIndex == nil else { return }
            var own: [String: Set<String>] = [:], retry = false
            for (offset, history) in loaded.enumerated() {
                // Validation still checks the live file before adopting its decoded state.
                // Even these small stat/cache operations become a visible pause when a cold
                // library has many journals, so do not commit the whole library in one turn.
                if offset > 0, offset.isMultiple(of: 8) {
                    await Task.yield()
                    try Task.checkCancellation()
                    guard stillCurrent() else { throw CancellationError() }
                    guard generation == indexGeneration else { continue preparing }
                    guard ownIndex == nil else { return }
                }
                guard let state = history.state else { continue } // `read` handles corruption on demand.
                let id = state.bookId
                if revisions[id] != captured[id] { continue }
                guard history.stable, FileStamp.read(history.file) == history.stamp else { retry = true; continue }
                if cached[id] == nil { cached[id] = state; cachedStamps[id] = history.stamp }
                if history.ownHistory { own[id] = state.pending }
            }
            if retry { continue }
            for (id, revision) in revisions where captured[id] != revision {
                if let state = cached[id], state.heads.values.contains(where: { $0.deviceId == device.id }) { own[id] = state.pending }
                else { own[id] = nil }
            }
            if ownIndex == nil { ownIndex = own }
        }
    }

    private func remoteState(bookId: String, stillCurrent: @MainActor () -> Bool) async throws -> ReadingPositionState {
        while true {
            if let state = cached[bookId] { return state }
            let generation = indexGeneration, revision = revisions[bookId], file = fileURL(bookId)
            let history = await DiskHistory.read(file, expected: bookId, ownDevice: device.id)
            try Task.checkCancellation()
            guard stillCurrent() else { throw CancellationError() }
            guard generation == indexGeneration, revisions[bookId] == revision,
                  history.stable, FileStamp.read(file) == history.stamp else { continue }
            if let state = history.state { cached[bookId] = state; cachedStamps[bookId] = history.stamp; return state }
            if history.stamp != nil { invalidateCorrupt(bookId, file: file) }
            return ReadingPositionState(bookId: bookId)
        }
    }

    nonisolated private struct DiskHistory: Sendable {
        let file: URL
        let stamp: FileStamp?
        let stable: Bool
        let state: ReadingPositionState?
        let ownHistory: Bool
        private static func load(_ file: URL, expected: String?, ownDevice: String) -> Self {
            let stamp = FileStamp.read(file)
            var state = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(ReadingPositionState.self, from: $0) }
            if let value = state {
                let expectedFile = ReadingPositionRepository.journalURL(value.bookId, in: file.deletingLastPathComponent())
                if !ReadingPositionProtocol.validID(value.bookId) || expectedFile != file ||
                    (expected != nil && value.bookId != expected) ||
                    !value.heads.values.allSatisfy(\.isValid) || !value.events.allSatisfy(\.isValid) { state = nil }
            }
            return Self(file: file, stamp: stamp, stable: FileStamp.read(file) == stamp, state: state,
                        ownHistory: state?.heads.values.contains { $0.deviceId == ownDevice } ?? false)
        }
        @concurrent static func read(_ file: URL, expected: String, ownDevice: String) async -> Self {
            load(file, expected: expected, ownDevice: ownDevice)
        }
        @concurrent static func all(in directory: URL, ownDevice: String) async -> [Self] {
            ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix("book-") && $0.pathExtension == "json" }
                .map { load($0, expected: nil, ownDevice: ownDevice) }
        }
    }

    nonisolated private struct FileStamp: Equatable, Sendable {
        let number: UInt64?
        let created: Date?
        let modified: Date?
        let size: UInt64?
        static func read(_ file: URL) -> Self? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
            return Self(number: attributes[.systemFileNumber] as? UInt64, created: attributes[.creationDate] as? Date,
                        modified: attributes[.modificationDate] as? Date, size: attributes[.size] as? UInt64)
        }
        static func identity(_ root: URL) -> Self? {
            read(root).map { Self(number: $0.number, created: $0.created, modified: nil, size: nil) }
        }
    }

    private struct JournalFragments {
        private struct Header: Encodable {
            var bookId: String
            var heads: [String: ReadingPositionEvent]
            var pending: Set<String>
        }

        private struct EncodedEvent {
            var event: ReadingPositionEvent
            var data: Data
        }

        private var bookId: String?
        private var events: [String: EncodedEvent] = [:]

        mutating func encode(_ state: ReadingPositionState, with encoder: JSONEncoder) throws -> Data {
            // Keep one recently written journal's event bytes. Old events can contain hundreds
            // of causal observations. JSONEncoder cannot reuse encoded members of an array, so
            // Foundation encodes the header and event fragments before the fixed array is joined.
            let header = try encoder.encode(Header(bookId: state.bookId, heads: state.heads, pending: state.pending))
            var body = Data()
            body.append(header.dropLast())
            body.append(contentsOf: ",\"events\":[".utf8)
            let previous = bookId == state.bookId ? events : [:]
            var next: [String: EncodedEvent] = [:]
            next.reserveCapacity(state.events.count)
            for (index, event) in state.events.enumerated() {
                if index > 0 { body.append(0x2c) }
                let fragment: EncodedEvent
                if let prior = previous[event.id], prior.event == event {
                    fragment = prior
                } else {
                    fragment = EncodedEvent(event: event, data: try encoder.encode(event))
                }
                body.append(fragment.data)
                next[event.id] = fragment
            }
            body.append(contentsOf: "]}".utf8)
            bookId = state.bookId
            events = next
            return body
        }

        mutating func discard(bookId: String) {
            if self.bookId == bookId { self = JournalFragments() }
        }
    }

    nonisolated private struct RemoteMerge: Sendable {
        let state: ReadingPositionState
        let body: Data
        let writeJournal: Bool
        let winner: ReadingPositionEvent?
        let bookmarkBody: Data?
        let moved: Bool
        let ownHistory: Bool

        @concurrent static func decode(_ body: Data, bookId: String, writer: String) async throws -> [ReadingPositionEvent] {
            try Task.checkCancellation()
            let journal = try JSONDecoder().decode(ReadingPositionJournal.self, from: body)
            var incoming = Dictionary((journal.events + journal.heads).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values.map { $0 }
            incoming.sort(by: ReadingPositionEvent.ordered)
            guard journal.version == 1, journal.bookId == bookId, journal.deviceId == writer,
                  ReadingPositionProtocol.validID(bookId), incoming.count <= 512,
                  incoming.allSatisfy({ $0.deviceId == writer && $0.bookId == bookId && $0.isValid }) else {
                throw ReadingPositionProtocolError.invalidJournal
            }
            return incoming
        }

        @concurrent static func prepare(body source: Data, bookId: String, writer: String,
                                        state: ReadingPositionState, bookmark: Bookmark?,
                                        knownJournal: Bool, ownDevice: String) async throws -> Self {
            try Task.checkCancellation()
            // Keep the decoded input's lifetime here too: releasing discarded events with large
            // frontiers must not add a hidden deallocation pause to the main-actor commit.
            let incoming = try await decode(source, bookId: bookId, writer: writer)
            var observed = state
            if let bookmark {
                let time = bookmark.lastModified?.timeIntervalSinceReferenceDate ?? 0
                if abs(time) <= 1e12, state.winner.map({ ReadingPositionProtocol.wireMillis(time) > ReadingPositionProtocol.wireMillis($0.compatibilityAt) }) ?? true {
                    observed = ReadingPositionRepository.importing(bookmark, into: state)
                }
            }
            let merged = try observed.merging(incoming), winner = merged.winner
            let encoder = JSONEncoder()
            let unchanged = knownJournal && merged == state
            let body = unchanged ? Data() : try encoder.encode(merged), projection = winner?.bookmark
            let bookmarkBody = projection != nil && projection != bookmark ? try encoder.encode(projection!) : nil
            try Task.checkCancellation()
            return Self(state: merged, body: body, writeJournal: !unchanged,
                        winner: winner, bookmarkBody: bookmarkBody,
                        moved: winner.map { event in bookmark.map { !event.position.samePlace(as: ReadingPosition($0)) } ?? true } ?? false,
                        ownHistory: merged.heads.values.contains { $0.deviceId == ownDevice })
        }
    }
    func export(bookId: String) -> ReadingPositionJournal? {
        let state = read(bookId), heads = stateHeads(bookId: bookId)
        guard !heads.isEmpty else { return nil }
        let events = state.events.filter { $0.deviceId == device.id }
        return ReadingPositionJournal(bookId: bookId, deviceId: device.id, events: events, heads: heads)
    }
    func acknowledge(bookId: String, ids: Set<String>) {
        var state = read(bookId); state.pending.subtract(ids)
        _ = try? persist(state, root: nil)
    }
    func ownHistories() -> [String: Set<String>] {
        if ownIndex == nil {
            ownIndex = [:]
            for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where file.lastPathComponent.hasPrefix("book-") && file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(ReadingPositionState.self, from: data),
                      state.heads.values.contains(where: { $0.deviceId == device.id }) else { continue }
                ownIndex?[state.bookId] = state.pending
            }
        }
        return ownIndex ?? [:]
    }
    /// The journal is committed before its bookmark projection; its time reveals a projection
    /// that was never written (the process ended in between, or the bookmark write failed).
    func journalModified(bookId: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: fileURL(bookId).path))?[.modificationDate] as? Date
    }
    func loadSyncIndex() -> (Data?, Int) { ((try? Data(contentsOf: directory.appendingPathComponent("sync-index.json"))), indexGeneration) }
    func saveSyncIndex(_ data: Data, generation: Int) {
        guard generation == indexGeneration else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent("sync-index.json"), options: .atomic)
    }
    func snapshot(bookId: String) -> ReadingPositionState { read(bookId) }
    #if DEBUG
    /// Drops every journal and the sync index, as on a new installation, under a new origin so
    /// no sequence the server already holds is reused. Tests simulate a fresh install with it.
    func removeAllHistory() {
        try? FileManager.default.removeItem(at: directory)
        cached = [:]; cachedWinners = [:]; cachedStamps = [:]; ownIndex = nil; sessions = [:]; sequence = 0
        journalFragments = JournalFragments()
        ambiguousIDs = []
        indexGeneration += 1
        origin = UUID().uuidString.lowercased()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let identity = ["deviceId": device.id, "origin": origin]
        if let data = try? encoder.encode(identity) { try? data.write(to: directory.appendingPathComponent("origin.json"), options: .atomic) }
    }
    #endif
    private func stateHeads(bookId: String) -> [ReadingPositionEvent] {
        read(bookId).heads.values.filter { $0.deviceId == device.id }.sorted { $0.originId < $1.originId }
    }
    private func read(_ bookId: String) -> ReadingPositionState {
        if let state = cached[bookId] { return state }
        let file = fileURL(bookId)
        guard FileManager.default.fileExists(atPath: file.path) else { return ReadingPositionState(bookId: bookId) }
        if let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(ReadingPositionState.self, from: data),
           state.bookId == bookId, state.heads.values.allSatisfy(\.isValid), state.events.allSatisfy(\.isValid) {
            cached[bookId] = state; cachedStamps[bookId] = FileStamp.read(file); return state
        }
        invalidateCorrupt(bookId, file: file)
        return ReadingPositionState(bookId: bookId)
    }
    private func invalidateCorrupt(_ bookId: String, file: URL) {
        try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension(UUID().uuidString + ".corrupt"))
        cached[bookId] = nil; cachedWinners[bookId] = nil; cachedStamps[bookId] = nil; ownIndex?[bookId] = nil
        journalFragments.discard(bookId: bookId)
        indexGeneration += 1
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("sync-index.json"))
        // A lost journal must never reuse a sequence whose higher value exists on the server.
        origin = UUID().uuidString.lowercased()
        let identity = ["deviceId": device.id, "origin": origin]
        if let data = try? encoder.encode(identity) { try? data.write(to: directory.appendingPathComponent("origin.json"), options: .atomic) }
    }
    private func observing(bookId: String, root: URL) -> ReadingPositionState {
        let state = read(bookId)
        guard let bookmark = BookStorage.loadBookmark(root: root) else { return state }
        let time = bookmark.lastModified?.timeIntervalSinceReferenceDate ?? 0
        guard abs(time) <= 1e12 else { return state }
        if let winner = cachedWinners[bookId] ?? state.winner,
           ReadingPositionProtocol.wireMillis(time) <= ReadingPositionProtocol.wireMillis(winner.compatibilityAt) { return state }
        return Self.importing(bookmark, into: state)
    }
    nonisolated private static func importing(_ projected: Bookmark, into state: ReadingPositionState) -> ReadingPositionState {
        let position = ReadingPosition(chapterIndex: max(0, projected.chapterIndex),
            progress: projected.progress.isFinite ? min(max(projected.progress, 0), 1) : 0, characterCount: max(0, projected.characterCount))
        let time = projected.lastModified?.timeIntervalSinceReferenceDate
        let validTime = time.flatMap { abs($0) <= 1e12 ? $0 : nil }
        nonisolated struct Legacy: Codable { var chapterIndex: Int; var progress: Double; var characterCount: Int; var lastModified: Double? }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(Legacy(chapterIndex: position.chapterIndex, progress: position.progress,
            characterCount: position.characterCount, lastModified: validTime))) ?? Data()
        let id = "legacy-" + Self.digest(body)
        let event = ReadingPositionEvent(id: id, deviceId: "legacy", deviceName: "Legacy client", originId: id,
            sequence: 1, sessionId: "legacy", action: "legacy", from: nil, position: position,
            occurredAt: validTime ?? 0, compatibilityAt: validTime ?? 0, basedOn: nil,
            seen: ReadingPositionProtocol.boundedFrontier(state.frontier.filter { $0.key != id }, ownOrigin: id,
                winnerOrigin: state.winner?.originId, heads: state.heads),
            missingTimestamp: validTime == nil, bookId: state.bookId)
        var retired = state; retired.heads = retired.heads.filter { $0.value.action != "legacy" }
        return (try? retired.merging([event])) ?? state
    }
    @discardableResult
    private func persist(_ state: ReadingPositionState, root: URL?) throws -> ReadingPositionEvent? {
        let file = fileURL(state.bookId)
        let unchanged = cached[state.bookId] == state && cachedStamps[state.bookId] != nil &&
            cachedStamps[state.bookId] == FileStamp.read(file)
        if !unchanged {
            let body = try journalFragments.encode(state, with: encoder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try body.write(to: file, options: .atomic)
            cached[state.bookId] = state
            cachedStamps[state.bookId] = FileStamp.read(file)
            revisions[state.bookId, default: 0] &+= 1
            if ownIndex != nil {
                ownIndex?[state.bookId] = state.heads.values.contains { $0.deviceId == device.id } ? state.pending : nil
            }
        }
        // The displayed winner is already known for an unchanged journal. Reuse it on the
        // next turn instead of sending the same causal frontier back through the core.
        let winner = (unchanged ? cachedWinners[state.bookId] : nil) ?? state.winner
        cachedWinners[state.bookId] = winner
        if let root, FileManager.default.fileExists(atPath: root.path), let winner,
           !sameBookmark(BookStorage.loadBookmark(root: root), winner.bookmark) {
            // The root must already exist; final queued writes cannot recreate a deleted book.
            try BookStorage.save(winner.bookmark, inside: root, as: FileNames.bookmark)
        }
        sessions[state.bookId]?.removeAll { $0.value == nil }
        for weakSession in sessions[state.bookId] ?? [] { weakSession.value?.adoptSamePlace(state, winner: winner) }
        return winner
    }
    private func sameBookmark(_ lhs: Bookmark?, _ rhs: Bookmark) -> Bool {
        guard let lhs else { return false }
        return lhs.chapterIndex == rhs.chapterIndex && lhs.progress == rhs.progress && lhs.characterCount == rhs.characterCount && lhs.lastModified == rhs.lastModified
    }
    private func fileURL(_ bookId: String) -> URL { Self.journalURL(bookId, in: directory) }
    nonisolated static func journalURL(_ bookId: String, in directory: URL) -> URL {
        directory.appendingPathComponent("book-" + digest(Data(bookId.utf8)) + ".json")
    }
    nonisolated static func digest(_ data: Data) -> String { SHA256.hash(data: data).lowercaseHex }
}

nonisolated extension ReadingPosition {
    init(_ bookmark: Bookmark) { self.init(chapterIndex: bookmark.chapterIndex, progress: bookmark.progress, characterCount: bookmark.characterCount) }
}
nonisolated extension ReadingPositionEvent {
    var bookmark: Bookmark { Bookmark(chapterIndex: position.chapterIndex, progress: position.progress,
        characterCount: position.characterCount, lastModified: missingTimestamp ? nil : Date(timeIntervalSinceReferenceDate: compatibilityAt)) }
}
