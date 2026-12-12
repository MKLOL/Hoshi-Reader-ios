//
//  BookStorage.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import EPUBKit
import Foundation

nonisolated enum FileNames: Sendable {
    static let metadata = "metadata.json"
    static let bookmark = "bookmark.json"
    static let bookinfo = "bookinfo.json"
    static let shelves = "shelves.json"
    static let statistics = "statistics.json"
    /// Manga reading statistics sidecar (page/time based), kept separate from the
    /// character-based EPUB `statistics.json`.
    static let mangaStatistics = "manga_statistics.json"
    static let sasayakiMatch = "sasayaki_match.json"
    static let sasayakiPlayback = "sasayaki_playback.json"
    static let highlights = "highlights.json"
    /// Cover thumbnail generated locally for a synced book whose payload shipped none. Distinct
    /// from the import-time `cover.jpg` so it can be excluded from the payload content hash —
    /// a receiver-generated file must never make local content look different from the origin's.
    static let generatedCover = ".generated_cover.jpg"
    /// Mokuro manga sidecar (raw mokuro tool output, copied verbatim into the book dir). Its
    /// presence marks a book directory as a manga volume.
    static let mokuro = "mokuro.json"
    /// Per-manga ChatGPT exchange history.
    static let aiChatLog = "ai_chat_log.json"
    /// Pre-computed offline translations for this volume's speech bubbles, produced by the
    /// desktop pre-translation tool and synced as `books/{syncId}/pretranslations`. A read-only
    /// cache — deliberately NOT chat history.
    static let pretranslations = "pretranslations.json"
    /// Pre-computed offline translations for an EPUB's sentences, produced by the desktop tool and
    /// synced as `books/{syncId}/sentences`. The novel counterpart of `pretranslations.json`; a
    /// separate name so the bubble-addressed store can never read a sentence-addressed blob.
    static let sentenceTranslations = "sentence_translations.json"
    /// Subfolder of flattened page images inside a mokuro book directory.
    static let mokuroImages = "images"
}

struct BookStorage {
    /// Looked up once: sync asks for it dozens of times on every five-second poll.
    private static let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first

    static func getAppDirectory() throws -> URL {
        guard let url = applicationSupport else {
            throw BookStorageError.appDirectoryNotFound
        }
        if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }
    
    /// Earlier builds downloaded these files into this app-owned directory. Leave other files
    /// in place even when a user has put a custom model beside a catalog download.
    static func removeLegacyModelDownloads(in appSupport: URL) {
        let directory = appSupport.appendingPathComponent("Models", isDirectory: true)
        let names = Set([
            "gemma-2-2b-jpn-it-translate-Q8_0.gguf",
            "Qwen3.5-9B-Q3_K_S.gguf",
            "Qwen3.5-4B-Q4_K_M.gguf",
            "Qwen3.5-2B-Q4_K_M.gguf",
            "Qwen_Qwen3.5-0.8B-Q4_K_M.gguf",
            "Qwen2.5-7B-Instruct-Q4_K_M.gguf",
            "Qwen2.5-14B-Instruct-Q4_K_M.gguf",
            "Qwen2.5-1.5B-Instruct-Q4_K_M.gguf",
            "Qwen2.5-0.5B-Instruct-Q4_K_M.gguf",
        ])
        let manager = FileManager.default
        guard let directoryValues = try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]),
              directoryValues.isSymbolicLink != true,
              let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for file in files {
            let name = file.pathExtension == "part" ? file.deletingPathExtension().lastPathComponent : file.lastPathComponent
            if names.contains(name), (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? manager.removeItem(at: file)
            }
        }
    }

    static func migrateFromDocuments() {
        guard let appSupport = try? getAppDirectory(),
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        
        removeLegacyModelDownloads(in: appSupport)
        let migrated = UserDefaults.standard.bool(forKey: "migratedToAppSupport")
        guard !migrated else { return }
        
        let items = ["Books", "Fonts", "Dictionaries", "Audio", "anki_words.json", "anki_config.json"]
        for item in items {
            let src = documents.appendingPathComponent(item)
            let dst = appSupport.appendingPathComponent(item)
            guard FileManager.default.fileExists(atPath: src.path(percentEncoded: false)),
                  !FileManager.default.fileExists(atPath: dst.path(percentEncoded: false)) else { continue }
            try? FileManager.default.moveItem(at: src, to: dst)
        }
        
        UserDefaults.standard.set(true, forKey: "migratedToAppSupport")
    }
    
    static func getBooksDirectory() throws -> URL {
        #if DEBUG && targetEnvironment(simulator)
        if let fixture = HoshiAutomation.statisticsFixtureRoot {
            let books = fixture.appendingPathComponent("Books", isDirectory: true)
            try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
            return books
        }
        #endif
        return try getAppDirectory().appendingPathComponent("Books")
    }
    
    @discardableResult
    static func copySecurityScopedFile(from fileURL: URL, to destinationPath: String? = nil) throws -> URL {
        guard fileURL.startAccessingSecurityScopedResource() else {
            throw BookStorageError.accessDenied
        }
        defer { fileURL.stopAccessingSecurityScopedResource() }
        
        let appDirectory = try getAppDirectory()
        let destinationURL = appDirectory.appendingPathComponent(destinationPath ?? fileURL.lastPathComponent)
        
        let destinationFolder = destinationURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: destinationFolder.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        }
        
        try replaceFile(at: destinationURL, with: fileURL)
        return destinationURL
    }
    
    @discardableResult
    static func copyFile(from fileURL: URL, to destinationPath: String) throws -> URL {
        let appDirectory = try getAppDirectory()
        let destinationURL = appDirectory.appendingPathComponent(destinationPath)
        
        if destinationURL.path(percentEncoded: false) == fileURL.path(percentEncoded: false) {
            return destinationURL
        }
        
        let destinationFolder = destinationURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: destinationFolder.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        }
        
        try replaceFile(at: destinationURL, with: fileURL)
        return destinationURL
    }
    
    private static func replaceFile(at destination: URL, with source: URL) throws {
        try delete(at: destination)
        try FileManager.default.copyItem(at: source, to: destination)
    }
    
    /// Removes the staging folders that imports interrupted by the app closing left in
    /// `directory`. Call it at launch only: the folders are listed now, before any import of
    /// this launch can create one, and deleted off the main thread.
    static func removeInterruptedStaging(in directory: URL, prefix: String) {
        let leftovers = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
        guard !leftovers.isEmpty else { return }
        Task.detached(priority: .utility) {
            for leftover in leftovers { try? FileManager.default.removeItem(at: leftover) }
        }
    }

    static func delete(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            return
        }
        let wasBook = loadMetadata(root: url) != nil
        if wasBook { try StatisticsHistory.retain(root: url) }
        try FileManager.default.removeItem(at: url)
        if wasBook { NotificationCenter.default.post(name: .readingStatisticsChanged, object: nil) }
    }
    
    static func save<T: Encodable>(_ object: T, inside directory: URL, as fileName: String) throws {
        let targetURL = directory.appendingPathComponent(fileName)
        
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        let data = try encoder.encode(object)
        
        try data.write(to: targetURL, options: .atomic)
    }
    
    static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    
    /// Sync reads every book's metadata and bookmark on each five-second poll, and decoding them
    /// all again stalled scrolling in large libraries. A decoded file is kept until its
    /// modification date or size changes, which every write does.
    private static var decodedFiles: [String: (stamp: Date, size: Int, value: Any)] = [:]

    private static func decodeRemembered<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        let path = url.path(percentEncoded: false)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let stamp = attributes[.modificationDate] as? Date,
              let size = (attributes[.size] as? NSNumber)?.intValue else {
            decodedFiles[path] = nil
            return nil
        }
        if let remembered = decodedFiles[path], remembered.stamp == stamp, remembered.size == size,
           let value = remembered.value as? T { return value }
        let value = try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        if decodedFiles.count >= 4_096 { decodedFiles.removeAll(keepingCapacity: true) }
        decodedFiles[path] = (stamp, size, value)
        return value
    }

    static func loadBookmark(root: URL) -> Bookmark? {
        (try? decodeRemembered(Bookmark.self, from: root.appendingPathComponent(FileNames.bookmark))) ?? nil
    }
    
    static func loadBookInfo(root: URL) -> BookInfo? {
        load(BookInfo.self, from: root.appendingPathComponent(FileNames.bookinfo))
    }
    
    static func loadMetadata(root: URL) -> BookMetadata? {
        (try? decodeRemembered(BookMetadata.self, from: root.appendingPathComponent(FileNames.metadata))) ?? nil
    }
    
    static func loadStatistics(root: URL) -> [Statistics]? {
        load([Statistics].self, from: root.appendingPathComponent(FileNames.statistics))
    }

    static func loadMangaStatistics(root: URL) -> [Statistics]? {
        load([Statistics].self, from: root.appendingPathComponent(FileNames.mangaStatistics))
    }
    
    static func loadSasayakiMatch(root: URL) -> SasayakiMatchData? {
        load(SasayakiMatchData.self, from: root.appendingPathComponent(FileNames.sasayakiMatch))
    }
    
    static func loadSasayakiPlayback(root: URL) -> SasayakiPlaybackData? {
        load(SasayakiPlaybackData.self, from: root.appendingPathComponent(FileNames.sasayakiPlayback))
    }
    
    static func loadHighlights(root: URL) -> [Highlight]? {
        load([Highlight].self, from: root.appendingPathComponent(FileNames.highlights))
    }
    
    static func loadShelves() -> [BookShelf]? {
        guard let booksDirectory = try? getBooksDirectory() else { return nil }
        return load([BookShelf].self, from: booksDirectory.appendingPathComponent(FileNames.shelves))
    }
    
    static func loadAllBooks() throws -> [BookMetadata] {
        let booksDirectory = try getBooksDirectory()
        
        if !FileManager.default.fileExists(atPath: booksDirectory.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: booksDirectory, withIntermediateDirectories: true)
        }
        
        var books: [BookMetadata] = []
        var roots: [URL] = []
        
        let contents = try FileManager.default.contentsOfDirectory(
            at: booksDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        
        for url in contents {
            let resources = try url.resourceValues(forKeys: [.isDirectoryKey])
            guard resources.isDirectory == true else {
                continue
            }
            
            if let book = try decodeRemembered(BookMetadata.self, from: url.appendingPathComponent(FileNames.metadata)) {
                books.append(book)
                roots.append(url)
            }
        }

        let (resolved, retired) = separatingLegacySyncIds(books, quarantined: ReadingPositionRepository.shared.ambiguousIDs)
        // Preserve the ambiguous history before either metadata write can hide the collision.
        if !retired.isEmpty { try ReadingPositionRepository.shared.quarantineCollisions(retired) }
        for i in books.indices where books[i].syncId != resolved[i].syncId {
            try save(resolved[i], inside: roots[i], as: FileNames.metadata)
        }
        return resolved
    }
    
    static func loadEpub(_ path: URL) throws -> EPUBDocument {
        let parser = EPUBParser()
        do {
            return try parser.parse(documentAt: path)
        } catch {
            throw BookStorageError.epubImportFailed(error)
        }
    }
    
    enum BookStorageError: LocalizedError {
        case accessDenied
        case appDirectoryNotFound
        case epubImportFailed(Error)
        
        var errorDescription: String? {
            switch self {
            case .accessDenied:
                return "Could not access .epub file"
            case .appDirectoryNotFound:
                return "App directory not found"
            case .epubImportFailed(let error):
                return "Could not import .epub file: \(error.localizedDescription)"
            }
        }
    }
}
