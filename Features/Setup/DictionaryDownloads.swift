import Foundation
import CHoshiDicts
import CxxStdlib

typealias DictionaryDownloads = YomitanDownload

nonisolated extension YomitanDownload {
    /// Hidden folders beside the dictionaries that hold an import until it is complete.
    static let stagingPrefix = ".import-"
    /// The native importer writes index.json first and this marker last. An interrupted
    /// import must not be listed as installed or skipped by the next setup attempt.
    static func isImportedDictionary(at directory: URL) -> Bool {
        guard (try? directory.appendingPathComponent(".hoshidicts_1")
            .resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        return ["blobs.bin", "hash.table"].allSatisfy { name in
            guard let values = try? directory.appendingPathComponent(name)
                .resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
            return values.isRegularFile == true && (values.fileSize ?? 0) > 0
        }
    }

    static func index(from url: URL) async throws -> DictionaryIndex {
        let data = try await fetch(from: url) { try await URLSession.shared.data(for: $0) }
        return try JSONDecoder().decode(DictionaryIndex.self, from: data)
    }

    @discardableResult
    static func importArchive(at file: URL, to directory: URL) throws -> String {
        let files = FileManager.default
        // Import under a hidden sibling on the same volume. Neither storage scans nor the
        // active lookup query should observe half-written banks, including during updates.
        let staging = directory.appendingPathComponent("\(stagingPrefix)\(UUID())", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        // The default importer queues CPU-count + 4 banks. Limit it to two on mobile;
        // JMdict expands to over 170 MB before its indexes and glossaries are built.
        let result = dictionary_importer.import(std.string(file.path(percentEncoded: false)),
                                                std.string(staging.path(percentEncoded: false)), true)
        guard result.success else {
            let detail = result.errors.map { cxxStringToSwift($0) }.joined(separator: "; ")
            throw DictionaryDownloadError.importFailed(detail.isEmpty ? "Invalid dictionary archive." : detail)
        }
        let title = cxxStringToSwift(result.title)
        // The title comes from the archive and names the dictionary's folder. One that is empty,
        // hidden or a path would be listed nowhere, or would replace a folder that is not a
        // dictionary.
        guard !title.isEmpty, !title.hasPrefix("."), !title.contains("/"), !title.contains("\0") else {
            throw DictionaryDownloadError.importFailed("The dictionary has a name that cannot be used.")
        }
        let imported = staging.appendingPathComponent(title, isDirectory: true)
        guard isImportedDictionary(at: imported) else {
            throw DictionaryDownloadError.importFailed("The dictionary import did not finish.")
        }
        let destination = directory.appendingPathComponent(title, isDirectory: true)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: imported)
        } else {
            try files.moveItem(at: imported, to: destination)
        }
        return title
    }
}
