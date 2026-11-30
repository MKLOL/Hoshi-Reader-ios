import CloudKit
import Foundation

/// The zone change token and its complete projection are checkpointed together. Writes always
/// carry the fetched record's change tag so concurrent saves can be merged on the next attempt.
nonisolated struct ICloudStatisticsCache: Codable, Sendable {
    var days: [String: ICloudStatisticsDay] = [:]
    var token: Data?

    private static func file(account: String) throws -> URL {
        let url = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var dir = url.appendingPathComponent("PrivateReadingStatistics", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try dir.setResourceValues(flags)
        return dir.appendingPathComponent(account + ".json")
    }

    @concurrent static func load(account: String) async throws -> Self {
        let file = try file(account: account)
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        // The server is authoritative for this derived cache. A damaged cache restarts the zone scan.
        return (try? JSONDecoder().decode(Self.self, from: Data(contentsOf: file))) ?? Self()
    }

    @concurrent func persist(account: String) async throws {
        try Task.checkCancellation()
        try JSONEncoder().encode(self).write(to: Self.file(account: account), options: .atomic)
    }
}

nonisolated protocol ICloudStatisticsTransport: Sendable {
    func account() async throws -> String
    func prepareZone() async throws
    func pull(_ old: ICloudStatisticsCache) async throws -> ICloudStatisticsCache
    func push(_ local: [ICloudStatisticsDay], cached: ICloudStatisticsCache, account expectedAccount: String) async throws -> Bool
}

nonisolated struct ICloudStatisticsDatabase: ICloudStatisticsTransport {
    static let containerID = "iCloud.com.dragosristache.suimanga"
    static let type = "ReadingStatisticsDay"
    static let zoneID = CKRecordZone.ID(zoneName: "ReadingStatistics", ownerName: CKCurrentUserDefaultName)
    let container = CKContainer(identifier: containerID)
    private var database: CKDatabase { container.privateCloudDatabase }

    func account() async throws -> String {
        switch try await container.accountStatus() {
        case .available: break
        case .noAccount, .restricted: throw ICloudStatisticsError.signedOut
        default: throw ICloudStatisticsError.unavailable
        }
        return ICloudStatisticsDay.bookKey(try await container.userRecordID().recordName)
    }

    func prepareZone() async throws {
        do { _ = try await database.recordZone(for: Self.zoneID) }
        catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            _ = try await database.save(CKRecordZone(zoneID: Self.zoneID))
        }
    }

    private func day(_ record: CKRecord) throws -> ICloudStatisticsDay {
        guard record.recordType == Self.type, let data = record["payload"] as? Data else {
            throw ICloudStatisticsError.invalidData
        }
        return try ICloudStatisticsDay.decode(data, key: record.recordID.recordName)
    }

    func pull(_ old: ICloudStatisticsCache) async throws -> ICloudStatisticsCache {
        var cache = old
        var token = try? old.token.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
        if token == nil { cache = ICloudStatisticsCache() }
        while true {
            try Task.checkCancellation()
            do {
                let changes = try await database.recordZoneChanges(inZoneWith: Self.zoneID, since: token, resultsLimit: 200)
                for (id, result) in changes.modificationResultsByID {
                    let record = try result.get().record
                    if record.recordType == Self.type { cache.days[id.recordName] = try day(record) }
                }
                for deletion in changes.deletions { cache.days[deletion.recordID.recordName] = nil }
                token = changes.changeToken
                if !changes.moreComing {
                    cache.token = try NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true)
                    return cache
                }
            } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
                cache = ICloudStatisticsCache()
                token = nil
            }
        }
    }

    func push(_ local: [ICloudStatisticsDay], cached: ICloudStatisticsCache, account expectedAccount: String) async throws -> Bool {
        var savedChanges = false
        let pending = local.filter { day in
            guard let remote = cached.days[day.key] else { return true }
            return remote.merging(day) != remote
        }
        for start in stride(from: 0, to: pending.count, by: 50) {
            try Task.checkCancellation()
            let chunk = pending[start..<min(start + 50, pending.count)]
            let ids = chunk.map { CKRecord.ID(recordName: $0.key, zoneID: Self.zoneID) }
            let fetched = try await database.records(for: ids)
            var updates: [CKRecord] = []
            for (row, id) in zip(chunk, ids) {
                guard let result = fetched[id] else { throw ICloudStatisticsError.invalidData }
                let record: CKRecord
                var merged = row
                switch result {
                case .success(let fetchedRecord):
                    record = fetchedRecord
                    let remote = try day(record)
                    merged = remote.merging(row)
                    if merged == remote { continue }
                case .failure(let error):
                    guard (error as? CKError)?.code == .unknownItem else { throw error }
                    record = CKRecord(recordType: Self.type, recordID: id)
                }
                record["payload"] = try JSONEncoder().encode(merged) as NSData
                updates.append(record)
            }
            guard !updates.isEmpty else { continue }
            guard try await account() == expectedAccount else { throw ICloudStatisticsError.accountChanged }
            try Task.checkCancellation()
            let saved = try await database.modifyRecords(saving: updates, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
            for record in updates {
                guard let result = saved.saveResults[record.recordID] else { throw ICloudStatisticsError.invalidData }
                _ = try result.get()
                savedChanges = true
            }
        }
        return savedChanges
    }
}
