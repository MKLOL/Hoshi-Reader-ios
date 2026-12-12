//
//  SyncCore.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Pure, cross-device-critical helpers for the HTTP KV sync protocol, ported byte-for-byte
//  from the Android client (features/sync/http/HttpSyncBlobs.kt) so the two platforms converge
//  on the same server blobs. Getting any of these subtly wrong silently desyncs or duplicates
//  books across platforms, so they are kept dependency-free and unit-verified.
//

import CryptoKit
import Foundation
import os

// MARK: - Sync id derivation

nonisolated private let syncIdMaxSegmentLength = 64
nonisolated private let syncIdHashHexLength = 16 // hex chars -> 8 bytes of the digest

/// Computes a stable, server-safe sync id from a book's title. Lowercase, replace every
/// non-`[a-z0-9]` character with `_`, collapse runs, trim. Titles that produce no ASCII slug
/// (e.g. Japanese-only titles) or an overlong slug get a deterministic short hash suffix.
///
/// Must stay byte-identical to Android `deriveSyncId` — two devices only converge on the same
/// book when this produces the same id. Returns `nil` for a blank title.
nonisolated func deriveSyncId(_ title: String?) -> String? {
    let raw = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty { return nil }

    var sanitizedScalars = String.UnicodeScalarView()
    for scalar in raw.lowercased().unicodeScalars {
        let v = scalar.value
        if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) { // a-z, 0-9
            sanitizedScalars.append(scalar)
        } else {
            sanitizedScalars.append("_")
        }
    }
    let sanitized = trimUnderscores(collapseUnderscores(String(sanitizedScalars)))

    if sanitized.isEmpty { return "book_\(shortTitleHash(raw))" }
    if sanitized.count <= syncIdMaxSegmentLength { return sanitized }

    let hash = shortTitleHash(raw)
    let prefixLength = syncIdMaxSegmentLength - hash.count - 1
    var prefix = trimUnderscores(String(sanitized.prefix(prefixLength)))
    if prefix.isEmpty { prefix = "book" }
    return "\(prefix)_\(hash)"
}

/// Computes the initial persisted sync id for a local import. The base title-only algorithm stays
/// Android-compatible for ordinary books; if the actual on-disk folder was uniquified for a title
/// collision, append a deterministic folder hash so the two local books do not share one server key.
nonisolated func deriveSyncId(_ title: String?, folderName: String?) -> String? {
    guard let base = deriveSyncId(title) else { return nil }
    let folder = (folderName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    // 青い空 1 and 赤い海 1 both have the legacy ASCII slug "1". Include the
    // original title when non-ASCII text would otherwise be discarded.
    let raw = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let hash: String
    if !folder.isEmpty, deriveSyncId(folder) != base {
        hash = shortTitleHash(folder)
    } else if raw.utf8.contains(where: { $0 > 127 }),
              raw.utf8.contains(where: { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) {
        hash = shortTitleHash(raw.precomposedStringWithCanonicalMapping)
    } else {
        return base
    }
    let prefixLength = syncIdMaxSegmentLength - hash.count - 1
    var prefix = trimUnderscores(String(base.prefix(max(1, prefixLength))))
    if prefix.isEmpty { prefix = "book" }
    return "\(prefix)_\(hash)"
}

/// Returns the stable sync id for a metadata record, backfilling legacy records from title+folder.
nonisolated func syncId(for metadata: BookMetadata) -> String? {
    metadata.syncId ?? deriveSyncId(metadata.title, folderName: metadata.folder)
}

/// A lone persisted ID remains authoritative. When multiple books hold the same old
/// title slug, use the individual bookmark files without copying their shared journal.
nonisolated func separatingLegacySyncIds(_ books: [BookMetadata], quarantined: Set<String> = [])
    -> (books: [BookMetadata], retired: Set<String>) {
    var known = Set<String>(), duplicates = Set<String>()
    for book in books {
        if let id = syncId(for: book), !known.insert(id).inserted { duplicates.insert(id) }
    }
    // A crash between metadata writes can leave just one old slug. Resume only
    // when both the quarantine marker and an already migrated sibling confirm it.
    if !quarantined.isDisjoint(with: known) {
        for book in books {
            guard let id = book.syncId, let slug = deriveSyncId(book.title), id != slug,
                  quarantined.contains(slug), known.contains(slug),
                  id == deriveSyncId(book.title, folderName: book.folder) else { continue }
            duplicates.insert(slug)
        }
    }
    guard !duplicates.isEmpty else { return (books, []) }
    let resolved = books.map { book in
        guard let id = book.syncId, duplicates.contains(id), id == deriveSyncId(book.title),
              let resolved = deriveSyncId(book.title, folderName: book.folder), resolved != id else { return book }
        var updated = book
        updated.syncId = resolved
        return updated
    }
    // An explicit server key still owned by another book must stay live.
    return (resolved, duplicates.subtracting(resolved.compactMap { syncId(for: $0) }))
}

nonisolated private func collapseUnderscores(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count)
    var prevUnderscore = false
    for ch in s {
        if ch == "_" {
            if !prevUnderscore { out.append(ch) }
            prevUnderscore = true
        } else {
            out.append(ch)
            prevUnderscore = false
        }
    }
    return out
}

nonisolated private func trimUnderscores(_ s: String) -> String {
    s.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
}

/// First 8 bytes of SHA-256(UTF-8 title), hex-encoded -> 16 hex chars. Hashes the trimmed-but-
/// NOT-lowercased title (matching Android `shortTitleHash`).
nonisolated func shortTitleHash(_ title: String) -> String {
    let digest = SHA256.hash(data: Data(title.utf8))
    return digest.prefix(syncIdHashHexLength / 2).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Hex

nonisolated private let lowercaseHexDigits = Array("0123456789abcdef".utf8)

nonisolated extension Sequence where Element == UInt8 {
    /// Lowercase hex of these bytes. The foreground poll hashes every bookmark; one
    /// `String(format:)` per byte made that a measurable part of each main-thread pass.
    var lowercaseHex: String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(underestimatedCount * 2)
        for byte in self {
            bytes.append(lowercaseHexDigits[Int(byte >> 4)])
            bytes.append(lowercaseHexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - Chat key

/// Suffix of a chat entry's KV key: `{rfc3339_utc}-{8-hex-content-hash}`, where the timestamp's
/// `:` are replaced with `-`, and the content hash is the first 4 bytes of
/// sha256("bubbleText|response"). Two devices that produced the same entry converge on one blob.
nonisolated func chatEntryKeySuffix(timestampAppleSeconds: Double, bubbleText: String, response: String) -> String {
    let rfc3339 = appleSecondsToRfc3339(timestampAppleSeconds).replacingOccurrences(of: ":", with: "-")
    let digest = SHA256.hash(data: Data("\(bubbleText)|\(response)".utf8))
    let short = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    return "\(rfc3339)-\(short)"
}

// MARK: - Timestamp helpers (Apple-reference seconds <-> RFC 3339)

/// Apple's reference date in Unix epoch seconds (2001-01-01T00:00:00Z). `Date`'s
/// `timeIntervalSinceReferenceDate` is already in this epoch, which keeps the iOS side clean.
nonisolated let appleReferenceEpoch: Double = 978_307_200

// `nonisolated(unsafe)`: the project defaults unannotated globals to `@MainActor`, but the sync
// helpers run off the main actor (detached reconcile + fire-and-forget push hooks). These
// formatters are configured once and only used for thread-safe `string(from:)` / `date(from:)`
// calls (ISO8601DateFormatter is documented safe for concurrent formatting/parsing), so opting
// them out of actor isolation is sound and required for off-main sync work.
nonisolated(unsafe) private let rfc3339SecondsFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime] // yyyy-MM-ddTHH:mm:ssZ (no fraction)
    f.timeZone = TimeZone(identifier: "UTC")
    return f
}()

nonisolated(unsafe) private let rfc3339FractionalFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone(identifier: "UTC")
    return f
}()

/// Formats Apple-reference seconds as RFC 3339 UTC, matching Java's `Instant.toString()`: no
/// fractional part when the millisecond component is zero, otherwise exactly 3 fraction digits.
/// Android always produces millisecond precision (built from `epochMilli`), so this exactly
/// reproduces its output — which matters because the value feeds both chat keys and LWW compares.
nonisolated func appleSecondsToRfc3339(_ appleSeconds: Double) -> String {
    let rawMillis = (appleSeconds + appleReferenceEpoch) * 1000.0
    // `Int64(Double)` traps on NaN/±inf/out-of-range input, and this runs from `AiChatEntry.id`
    // inside SwiftUI's ForEach: one corrupt or hostile synced `timestampSeconds` (e.g. 1e300)
    // would crash chat history forever and every sync push of that entry. Clamp to years 1–9999,
    // where RFC 3339 (and Android's `Instant.toString()`) is well-defined; every legitimate
    // value either client produces is far inside that range, so cross-device keys are unchanged.
    let minUnixMillis = -62_135_596_800_000.0 // 0001-01-01T00:00:00Z
    let maxUnixMillis = 253_402_300_799_999.0 // 9999-12-31T23:59:59.999Z
    let unixMillis = Int64(rawMillis.isNaN ? 0 : min(max(rawMillis, minUnixMillis), maxUnixMillis))
    var secs = unixMillis / 1000
    var millis = unixMillis % 1000
    if millis < 0 { millis += 1000; secs -= 1 } // floor split, matching Java epochMilli semantics
    let date = Date(timeIntervalSince1970: Double(secs))
    let base = rfc3339SecondsFormatter.string(from: date)
    if millis == 0 { return base }
    return String(base.dropLast()) + String(format: ".%03dZ", millis)
}

nonisolated func rfc3339ToAppleSeconds(_ rfc3339: String) -> Double {
    guard let date = parseRfc3339(rfc3339) else { return 0.0 }
    return date.timeIntervalSinceReferenceDate
}

/// Bookmark maps compare the same few thousand timestamps on every five-second poll, and each
/// ICU parse costs tens of microseconds on the main thread, so parsed values are remembered.
nonisolated private let rfc3339ParseCache = OSAllocatedUnfairLock(initialState: [String: Date?]())

nonisolated func parseRfc3339(_ s: String) -> Date? {
    if let remembered = rfc3339ParseCache.withLock({ $0[s] }) { return remembered }
    let parsed = rfc3339FractionalFormatter.date(from: s) ?? rfc3339SecondsFormatter.date(from: s)
    rfc3339ParseCache.withLock { cache in
        if cache.count >= 50_000 { cache.removeAll(keepingCapacity: true) }
        cache[s] = parsed
    }
    return parsed
}

/// RFC 3339 string for "now".
nonisolated func rfc3339Now() -> String { appleSecondsToRfc3339(Date().timeIntervalSinceReferenceDate) }

/// `Date` -> RFC 3339 (millisecond precision, Z suffix).
nonisolated func rfc3339(from date: Date) -> String { appleSecondsToRfc3339(date.timeIntervalSinceReferenceDate) }

/// Chronological comparison of RFC 3339 timestamps. Parses both to instants (so a fraction-less
/// "…56Z" sorts correctly against "…56.001Z"); falls back to lexicographic only if parsing fails.
/// Returns a negative/zero/positive Int like Kotlin `compareTo`.
nonisolated func compareRfc3339(_ a: String?, _ b: String?) -> Int {
    if let da = a.flatMap(parseRfc3339), let db = b.flatMap(parseRfc3339) {
        if da < db { return -1 }
        if da > db { return 1 }
        return 0
    }
    let sa = a ?? "", sb = b ?? ""
    if sa < sb { return -1 }
    if sa > sb { return 1 }
    return 0
}

/// Whichever of two RFC 3339 timestamps is later, or `nil` if both are nil.
nonisolated func maxRfc(_ left: String?, _ right: String?) -> String? {
    guard let left else { return right }
    guard let right else { return left }
    return compareRfc3339(left, right) >= 0 ? left : right
}

/// Re-import-after-tombstone guard: true iff local `importedAt` is strictly later than remote
/// `deletedAt` (the user re-imported after the tombstone was published, so the live copy wins).
/// Conservative on missing/unparseable data — the tombstone wins.
nonisolated func localImportedAtOverridesRemoteDeletion(localImportedAt: String?, remoteDeletedAt: String?) -> Bool {
    guard let localImportedAt, let remoteDeletedAt,
          let local = parseRfc3339(localImportedAt),
          let remote = parseRfc3339(remoteDeletedAt) else { return false }
    return local > remote
}

// MARK: - Key builders

nonisolated enum SyncKeys {
    static let allBooksPrefix = "books/"
    static let aiChatSettingsKey = "app/ai_chat_settings"

    static func bookmark(_ syncId: String) -> String { "books/\(syncId)/bookmark" }
    static func metadata(_ syncId: String) -> String { "books/\(syncId)/metadata" }
    static func chatPrefix(_ syncId: String) -> String { "books/\(syncId)/chat/" }
    static func chat(_ syncId: String, suffix: String) -> String { "books/\(syncId)/chat/\(suffix)" }
    static func payloadZip(_ syncId: String) -> String { "books/\(syncId)/payload.zip" }
    static func payloadManifest(_ syncId: String) -> String { "books/\(syncId)/payload.manifest" }
    /// One blob per book holding every bubble's pre-computed offline translation. Deliberately a
    /// single key rather than one per bubble: a volume has thousands of bubbles and the server is
    /// rate-limited, so per-bubble keys would take minutes per book to pull.
    static func pretranslations(_ syncId: String) -> String { "books/\(syncId)/pretranslations" }

    // MARK: - EPUB (iOS-only keyspace)

    /// EPUB content payload. Deliberately NOT `payload.zip`: Android's `parseBookKey` matches a
    /// closed set of suffixes and skips anything else without fetching it, so routing EPUBs to
    /// their own keys keeps the Android client completely unaffected by EPUB sync — it never
    /// downloads a book it was not built to expect. Widening this to the shared `payload.*` keys
    /// later is a one-line change on each platform.
    /// See docs/EPUB_TRANSLATION_ARCHITECTURE.md §4.
    static func epubZip(_ syncId: String) -> String { "books/\(syncId)/epub.zip" }
    static func epubManifest(_ syncId: String) -> String { "books/\(syncId)/epub.manifest" }
    /// One blob per book holding every sentence's pre-computed translation + explanation, keyed by
    /// the sentence's chapter address (`c{spine}s{normalizedStart}`). The EPUB counterpart of
    /// `pretranslations`, on its own key for the same Android-isolation reason.
    static func sentences(_ syncId: String) -> String { "books/\(syncId)/sentences" }
}

// MARK: - Edit-depth revision comparison (cross-device-critical; mirror of Android)

/// Which side of a sync comparison should win for a revisioned blob.
nonisolated enum SyncComparison {
    case localWins
    case remoteWins
    case tie
}

/// Compares by the user's event timestamp first; revision is only a deterministic tie-breaker.
/// This protects upgraded clients whose existing bookmark has no revision sidecar: an older
/// high-revision server value must never move a later local reading position backward.
nonisolated func compareRevisioned(
    localRev: Int?,
    remoteRev: Int?,
    localStamp: String?,
    remoteStamp: String?
) -> SyncComparison {
    let cmp = compareRfc3339(localStamp, remoteStamp)
    if cmp > 0 { return .localWins }
    if cmp < 0 { return .remoteWins }
    let lr = localRev ?? 0
    let rr = remoteRev ?? 0
    if lr != rr { return lr > rr ? .localWins : .remoteWins }
    return .tie
}

/// Shelf-placement LWW: apply the remote placement iff it is at least as fresh as the local
/// one (ties go to remote). Shared by the reconciler and the fire-and-forget metadata push.
nonisolated func shouldApplyRemoteShelfPlacement(remoteShelfUpdatedAt: String?, localShelvesUpdatedAt: String?) -> Bool {
    guard let localShelvesUpdatedAt else { return true }
    guard let remoteShelfUpdatedAt else { return false }
    return compareRfc3339(remoteShelfUpdatedAt, localShelvesUpdatedAt) >= 0
}

/// Uploading an unshelved book is not a shelf edit. Only legacy named placements need
/// the metadata timestamp as a fallback; an explicit removal retains its own stamp.
nonisolated func remoteShelfPlacementStamp(shelfName: String?, shelfUpdatedAt: String?, metadataModifiedAt: String) -> String? {
    shelfUpdatedAt ?? (shelfName == nil ? nil : metadataModifiedAt)
}
