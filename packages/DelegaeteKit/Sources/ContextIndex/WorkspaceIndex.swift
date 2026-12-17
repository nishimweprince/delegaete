import CoreServices
import CryptoKit
import Domain
import Foundation
import GRDB
import PDFKit
import Persistence
import SQLite3

public struct RetrievedSource: Codable, Sendable {
    public let id: String
    public let filename: String
    public let locator: String
    public let digest: String
    public let text: String
}

public struct RetrievalResult: Sendable {
    public let revision: Int64
    public let sources: [RetrievedSource]
}

public struct IndexSummary: Sendable {
    public let revision: Int64
    public let indexed: Int
    public let skipped: [String: String]
}

public actor WorkspaceIndex {
    private struct Passage: Sendable { let locator: String; let text: String }
    private struct Document: Sendable {
        let name: String
        let digest: String
        let status: String
        let passages: [Passage]
    }

    private let store: SessionStore
    private var watches: [UUID: FolderWatch] = [:]
    private var reconciliations: [UUID: Task<Void, Never>] = [:]

    public init(store: SessionStore) {
        self.store = store
    }

    public func addProfile(id: UUID = UUID(), name: String, directory: URL) async throws -> (UUID, EffectiveProfile) {
        let config = try WorkspaceFolder.load(directory)
        let bookmark = try WorkspaceFolder.bookmark(for: directory)
        let data = String(decoding: try JSONEncoder().encode(config.configuration), as: UTF8.self)
        try await store.database.write { db in
            try db.execute(sql: """
                INSERT INTO profile(id,name,folder_bookmark,config_json,created_at) VALUES(?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name, folder_bookmark=excluded.folder_bookmark,
                    config_json=excluded.config_json
                """, arguments: [id.uuidString, name, bookmark, data, SessionStore.timestamp()])
        }
        return (id, config)
    }

    public func watch(profile id: UUID, directory: URL,
                      updated: @escaping @Sendable (Result<IndexSummary, Error>) -> Void) throws {
        stopWatching(profile: id)
        watches[id] = try FolderWatch(directory: directory) { [weak self] in
            Task { await self?.debounce(profile: id, directory: directory, updated: updated) }
        }
    }

    public func stopWatching(profile id: UUID) {
        watches[id] = nil
        reconciliations.removeValue(forKey: id)?.cancel()
    }

    private func debounce(profile id: UUID, directory: URL,
                          updated: @escaping @Sendable (Result<IndexSummary, Error>) -> Void) {
        reconciliations[id]?.cancel()
        reconciliations[id] = Task {
            do {
                try await Task.sleep(for: .milliseconds(500))
                let summary = try await refresh(profile: id, directory: directory)
                if !Task.isCancelled { updated(.success(summary)) }
            } catch {
                if !Task.isCancelled { updated(.failure(error)) }
            }
        }
    }

    public func refresh(profile id: UUID, directory: URL) async throws -> IndexSummary {
        let key = id.uuidString
        let current = try await store.database.read { db in
            try Row.fetchAll(db, sql: "SELECT relative_path,content_hash,index_status FROM document WHERE profile_id=?",
                             arguments: [key]).reduce(into: [String: (hash: String, status: String)]()) { result, row in
                result[row["relative_path"]] = (row["content_hash"], row["index_status"])
            }
        }
        // File and PDF extraction runs off the session actor and request event loops.
        let documents = try Self.scan(directory, current: current)
        try Task.checkCancellation()
        return try await store.database.write { db in
            let paths = Set(documents.map(\.name))
            var changed = false
            let existing = try Row.fetchAll(db, sql: "SELECT id,relative_path,content_hash,index_status FROM document WHERE profile_id=?",
                                            arguments: [key])
            let previous = Dictionary(uniqueKeysWithValues: existing.map { row -> (String, Row) in (row["relative_path"], row) })
            for (path, row) in previous where !paths.contains(path) {
                let documentID: String = row["id"]
                try db.execute(sql: "DELETE FROM document WHERE id=?", arguments: [documentID])
                changed = true
            }
            for document in documents {
                let old = previous[document.name]
                let oldHash: String? = old?["content_hash"]
                let oldStatus: String? = old?["index_status"]
                if oldHash == document.digest, oldStatus == document.status { continue }
                if document.status == "indexed" && document.passages.isEmpty {
                    throw ServiceError("index_revision_changed", "The index changed during scanning.", retryable: true)
                }
                let documentID: String = old?["id"] ?? UUID().uuidString
                try db.execute(sql: """
                    INSERT INTO document(id,profile_id,relative_path,content_hash,index_status,updated_at) VALUES(?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET content_hash=excluded.content_hash,index_status=excluded.index_status,
                        updated_at=excluded.updated_at
                    """, arguments: [documentID, key, document.name, document.digest, document.status, SessionStore.timestamp()])
                try db.execute(sql: "DELETE FROM chunk WHERE document_id=?", arguments: [documentID])
                for (ordinal, passage) in document.passages.enumerated() {
                    try db.execute(sql: "INSERT INTO chunk(document_id,ordinal,text,locator) VALUES(?,?,?,?)",
                                   arguments: [documentID, ordinal, passage.text, passage.locator])
                }
                changed = true
            }
            if changed {
                try db.execute(sql: "UPDATE profile SET index_revision=index_revision+1 WHERE id=?", arguments: [key])
            }
            guard let revision = try Int64.fetchOne(db, sql: "SELECT index_revision FROM profile WHERE id=?", arguments: [key])
            else { throw ServiceError("profile_missing", "Select an existing workspace profile.") }
            return IndexSummary(revision: revision, indexed: documents.filter { $0.status == "indexed" }.count,
                                skipped: Dictionary(uniqueKeysWithValues: documents.filter { $0.status != "indexed" }
                                    .map { ($0.name, $0.status) }))
        }
    }

    public func retrieve(profile id: UUID, query: String, maxChunks: Int, maxTokens: Int) async throws -> RetrievalResult {
        let key = id.uuidString
        let terms = query.split { !$0.isLetter && !$0.isNumber }.prefix(24)
        let match = terms.map { "\"" + $0.prefix(64) + "\"" }.joined(separator: " OR ")
        let limit = min(max(maxChunks, 1), 6)
        let budget = min(max(maxTokens, 1), 1800)
        return try await store.database.read { db in
            let revision = try Int64.fetchOne(db, sql: "SELECT index_revision FROM profile WHERE id=?", arguments: [key]) ?? 0
            guard !match.isEmpty else { return RetrievalResult(revision: revision, sources: []) }
            let start = ContinuousClock.now
            let deadline = start.advanced(by: .milliseconds(100))
            let rows: [Row]
            do {
                rows = try withUnsafePointer(to: deadline) { pointer in
                    sqlite3_progress_handler(db.sqliteConnection, 1000, { context in
                        guard let context else { return 0 }
                        let bound = context.assumingMemoryBound(to: ContinuousClock.Instant.self).pointee
                        return ContinuousClock.now >= bound ? 1 : 0
                    }, UnsafeMutableRawPointer(mutating: pointer))
                    defer { sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
                    return try Row.fetchAll(db, sql: """
                        SELECT document.id AS document_id, chunk.ordinal, relative_path, content_hash, locator, chunk.text
                        FROM chunk_fts JOIN chunk ON chunk.rowid=chunk_fts.rowid
                        JOIN document ON chunk.document_id=document.id
                        WHERE chunk_fts MATCH ? AND document.profile_id=?
                        ORDER BY bm25(chunk_fts),relative_path,chunk.ordinal LIMIT 32
                        """, arguments: [match, key])
                }
            } catch let error as DatabaseError where error.resultCode == .SQLITE_INTERRUPT {
                return RetrievalResult(revision: revision, sources: [])
            }
            guard ContinuousClock.now < deadline else { return RetrievalResult(revision: revision, sources: []) }
            var sources: [RetrievedSource] = []
            var seen: Set<String> = []
            var remaining = budget
            for row in rows {
                guard sources.count < limit, remaining > 0 else { break }
                let text: String = row["text"]
                let tokens = Self.estimatedTokens(text)
                guard tokens <= remaining, seen.insert(text).inserted else { continue }
                let documentID: String = row["document_id"]
                let ordinal: Int = row["ordinal"]
                remaining -= tokens
                sources.append(RetrievedSource(id: "\(documentID):\(ordinal)", filename: row["relative_path"],
                                               locator: row["locator"], digest: row["content_hash"], text: text))
            }
            return RetrievalResult(revision: revision, sources: sources)
        }
    }

    private static func scan(_ directory: URL, current: [String: (hash: String, status: String)]) throws -> [Document] {
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        let context = directory.appending(path: "context", directoryHint: .isDirectory)
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        let resource = try context.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard resource.isDirectory == true, resource.isSymbolicLink == false else {
            throw ServiceError("context_directory", "Create a regular context folder within the workspace.")
        }
        let manager = FileManager.default
        var traversalError: Error?
        guard let traversal = manager.enumerator(at: context, includingPropertiesForKeys: Array(keys),
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                 errorHandler: { _, error in traversalError = error; return false })
        else { throw ServiceError("context_unavailable", "The workspace context folder could not be read.") }
        var documents: [Document] = []
        let contextPath = context.standardizedFileURL.path
        let contextPrefix = contextPath.hasSuffix("/") ? contextPath : contextPath + "/"
        for case let path as URL in traversal {
            try Task.checkCancellation()
            let fullPath = path.standardizedFileURL.path
            guard fullPath.hasPrefix(contextPrefix) else { continue }
            let name = String(fullPath.dropFirst(contextPrefix.count))
            let values = try path.resourceValues(forKeys: keys)
            if values.isSymbolicLink != false {
                traversal.skipDescendants()
                continue
            }
            guard values.isRegularFile == true else { continue }
            let ext = path.pathExtension.lowercased()
            guard ["pdf", "txt", "md", "markdown"].contains(ext) else { continue }
            guard let size = values.fileSize, size <= 25 * 1024 * 1024 else {
                documents.append(Document(name: name, digest: "", status: "file_too_large", passages: []))
                continue
            }
            let handle = try FileHandle(forReadingFrom: path)
            let data: Data
            do {
                defer { try? handle.close() }
                data = try handle.read(upToCount: 25 * 1024 * 1024 + 1) ?? Data()
            }
            guard data.count <= 25 * 1024 * 1024 else {
                documents.append(Document(name: name, digest: "", status: "file_too_large", passages: []))
                continue
            }
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if let record = current[name], record.hash == hash {
                documents.append(Document(name: name, digest: hash, status: record.status, passages: []))
                continue
            }
            let extracted = extract(data, ext: ext)
            documents.append(Document(name: name, digest: hash, status: extracted.status, passages: extracted.passages))
        }
        if let traversalError { throw traversalError }
        return documents
    }

    private static func extract(_ data: Data, ext: String) -> (status: String, passages: [Passage]) {
        if ext == "pdf" {
            guard let pdf = PDFDocument(data: data), !pdf.isLocked else { return ("pdf_unreadable", []) }
            guard pdf.pageCount <= 200 else { return ("pdf_page_limit", []) }
            let passages = (0..<pdf.pageCount).flatMap { page in
                chunk(pdf.page(at: page)?.string ?? "", locator: "Page \(page + 1)")
            }
            return (passages.isEmpty ? "pdf_no_text" : "indexed", passages)
        }
        guard let text = String(data: data, encoding: .utf8) else { return ("invalid_utf8", []) }
        var sections: [Passage] = []
        var locator = "Document"
        var paragraphs: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if ext != "txt", line.hasPrefix("#"), let space = line.firstIndex(of: " "),
               line[..<space].allSatisfy({ $0 == "#" }), line.distance(from: line.startIndex, to: space) <= 6 {
                sections += chunk(paragraphs.joined(separator: "\n"), locator: locator)
                locator = String(line[line.index(after: space)...].prefix(180))
                paragraphs.removeAll(keepingCapacity: true)
            } else {
                paragraphs.append(String(line))
            }
        }
        sections += chunk(paragraphs.joined(separator: "\n"), locator: locator)
        return (sections.isEmpty ? "no_text" : "indexed", sections)
    }

    private static func estimatedTokens(_ value: String) -> Int { max(1, (value.utf8.count + 3) / 4) }

    private static func chunk(_ text: String, locator: String) -> [Passage] {
        let words = text.split(whereSeparator: \.isWhitespace).flatMap { word -> [String] in
            if word.utf8.count <= 500 { return [String(word)] }
            var result: [String] = []
            var remainder = word
            while !remainder.isEmpty {
                let part = remainder.prefix(100)
                result.append(String(part))
                remainder = remainder.dropFirst(part.count)
            }
            return result
        }
        var result: [Passage] = []
        var start = 0
        while start < words.count {
            var end = start
            var size = 0
            while end < words.count {
                let next = estimatedTokens(words[end] + " ")
                if end > start && size + next > 350 { break }
                size += next
                end += 1
            }
            result.append(Passage(locator: locator, text: words[start..<end].joined(separator: " ")))
            if end == words.count { break }
            var overlap = 0
            var nextStart = end
            while nextStart > start + 1, overlap < 60 {
                nextStart -= 1
                overlap += estimatedTokens(words[nextStart] + " ")
            }
            start = nextStart
        }
        return result
    }
}

private final class FolderWatch {
    private let stream: FSEventStreamRef
    private let directory: URL
    private let scoped: Bool

    init(directory: URL, changed: @escaping @Sendable () -> Void) throws {
        self.directory = directory
        scoped = directory.startAccessingSecurityScopedResource()
        let callback = Callback(changed)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(), retain: { pointer in
            guard let pointer else { return nil }
            return UnsafeRawPointer(Unmanaged<Callback>.fromOpaque(pointer).retain().toOpaque())
        }, release: { pointer in
            if let pointer { Unmanaged<Callback>.fromOpaque(pointer).release() }
        }, copyDescription: nil)
        let path = directory.path(percentEncoded: false)
        guard let stream = FSEventStreamCreate(nil, { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().changed()
        }, &context, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1,
             FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)) else {
            if scoped { directory.stopAccessingSecurityScopedResource() }
            throw ServiceError("watch_unavailable", "macOS could not watch the workspace folder.")
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "app.delegaete.workspace-watch", qos: .utility))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            if scoped { directory.stopAccessingSecurityScopedResource() }
            throw ServiceError("watch_unavailable", "macOS could not start watching the workspace folder.")
        }
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        if scoped { directory.stopAccessingSecurityScopedResource() }
    }

    private final class Callback {
        let changed: @Sendable () -> Void
        init(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }
    }
}
