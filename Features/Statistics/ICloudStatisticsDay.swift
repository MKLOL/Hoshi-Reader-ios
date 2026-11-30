import Foundation
import CryptoKit

/// One cumulative row set per book and date. Book titles, files, bookmarks, account details
/// and device names never enter the private CloudKit record.
nonisolated struct ICloudStatisticsDay: Codable, Equatable, Sendable {
    var version = 1
    let book: String
    let date: String
    let manga: Bool
    var reading: [Statistics]
    var text: [MangaTextStatistic]

    var key: String { book + "." + date }

    static func bookKey(_ syncID: String) -> String {
        SHA256.hash(data: Data(syncID.utf8)).lowercaseHex
    }

    static func days(book: String, manga: Bool, reading: [Statistics], text: [MangaTextStatistic]) -> [Self] {
        let byDate = Dictionary(grouping: reading, by: \.dateKey)
        let textByDate = Dictionary(grouping: text, by: \.dateKey)
        return Set(byDate.keys).union(textByDate.keys).compactMap { date in
            guard ReadingDay.parse(date) != nil else { return nil }
            return Self(book: book, date: date, manga: manga,
                        reading: Statistics.merged((byDate[date] ?? []).map { $0.forPrivateCloud }),
                        text: MangaTextStatistic.merged((textByDate[date] ?? []).map {
                            var row = $0; row.deviceName = nil; return row
                        }))
        }
    }

    func merging(_ other: Self) -> Self {
        Self(book: book, date: date, manga: manga || other.manga,
             reading: Statistics.merged(reading + other.reading),
             text: MangaTextStatistic.merged(text + other.text))
    }

    static func decode(_ data: Data, key: String) throws -> Self {
        let day = try JSONDecoder().decode(Self.self, from: data)
        guard day.version == 1, day.key == key, day.book.utf8.count == 64,
              day.book.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ReadingDay.parse(day.date) != nil,
              day.reading.allSatisfy({ $0.dateKey == day.date && $0.title.isEmpty && $0.deviceName == nil }),
              day.text.allSatisfy({ $0.dateKey == day.date && $0.deviceName == nil }) else {
            throw ICloudStatisticsError.invalidData
        }
        return day
    }

    /// Reread only changed local files while the app is running. Each complete record stands
    /// alone, so a damaged sidecar can be retried without blocking the rest of the library.
    struct LocalScan: Sendable {
        var books: [String: (stamp: String, days: [ICloudStatisticsDay])] = [:]
        var incomplete = false
        var days: [ICloudStatisticsDay] { books.values.flatMap(\.days) }
    }

    @concurrent static func localDays(directory: URL, previous: LocalScan) async throws -> LocalScan {
        guard FileManager.default.fileExists(atPath: directory.path) else { return LocalScan() }
        let disk = await HttpStatisticsDisk.read(booksDirectory: directory, stateFile: HttpReadingStatisticsSync.stateFile)
        var scan = LocalScan(incomplete: !disk.errors.isEmpty)
        if disk.needsAbsorb {
            _ = try await StatisticsHistory.roots(directory: directory)
        }
        for item in disk.roots {
            try Task.checkCancellation()
            let stamp = disk.stamps[item.syncId] ?? ""
            if !disk.needsAbsorb, let earlier = previous.books[item.syncId], earlier.stamp == stamp {
                scan.books[item.syncId] = earlier
                continue
            }
            do {
                let fm = FileManager.default
                let readingURL = item.root.appendingPathComponent(FileNames.statistics)
                let textURL = item.root.appendingPathComponent(FileNames.mangaStatistics)
                guard fm.fileExists(atPath: readingURL.path) || fm.fileExists(atPath: textURL.path) else { continue }
                if !fm.fileExists(atPath: item.root.appendingPathComponent(ReadingStatisticsStore.migration).path) {
                    try await ReadingStatisticsStore.migrate(root: item.root)
                }
                let reading = fm.fileExists(atPath: readingURL.path) ? try JSONDecoder().decode([Statistics].self, from: Data(contentsOf: readingURL)) : []
                let text = fm.fileExists(atPath: textURL.path) ? try JSONDecoder().decode([MangaTextStatistic].self, from: Data(contentsOf: textURL)) : []
                let days = days(book: bookKey(item.syncId), manga: item.contentType == .mokuro, reading: reading, text: text)
                scan.books[item.syncId] = (stamp, days)
            } catch { scan.incomplete = true }
        }
        return scan
    }
}

private nonisolated extension Statistics {
    var forPrivateCloud: Self {
        Self(title: "", dateKey: dateKey, charactersRead: charactersRead, readingTime: readingTime,
             minReadingSpeed: minReadingSpeed, altMinReadingSpeed: altMinReadingSpeed, lastReadingSpeed: lastReadingSpeed,
             maxReadingSpeed: maxReadingSpeed, lastStatisticModified: lastStatisticModified,
             deviceId: deviceId, deviceName: nil, readingTimeByHour: readingTimeByHour, timeZone: timeZone,
             readingTimeByZone: readingTimeByZone, importedBaseline: importedBaseline, mangaPageSeconds: mangaPageSeconds)
    }
}

nonisolated enum ICloudStatisticsError: LocalizedError {
    case invalidData, unreadableLocalHistory, unavailable, signedOut, accountChanged
    var errorDescription: String? {
        switch self {
        case .invalidData: "An iCloud statistics record could not be read. Update the app and try again."
        case .unreadableLocalHistory: "Some local reading history could not be read. Your history is still on this device."
        case .unavailable: "iCloud is unavailable. Your reading history will sync when it reconnects."
        case .signedOut: "Sign in to iCloud in Settings to sync reading statistics."
        case .accountChanged: "Your iCloud account changed. Turn sync on to use the new account."
        }
    }
}
