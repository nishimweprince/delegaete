import Domain
import Foundation
import GRDB

public struct StoredSession: Codable, FetchableRecord, Sendable {
    public let id: String
    public let profileName: String
    public let state: SessionState
    public let startedAt: Int64
    public let endedAt: Int64?
    public let autoEnabled: Bool
    public let lastSeq: Int64

    enum CodingKeys: String, CodingKey {
        case id, state
        case profileName = "profile_name"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case autoEnabled = "auto_enabled"
        case lastSeq = "last_seq"
    }
}

public final class SessionStore: Sendable {
    public let database: DatabasePool
    public let attachmentDirectory: URL

    public static func defaultDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appending(path: "Delegaete", directoryHint: .isDirectory)
    }

    public init(directory: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        attachmentDirectory = directory.appending(path: "Attachments", directoryHint: .isDirectory)
        try files.createDirectory(at: attachmentDirectory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA secure_delete = ON") }
        database = try DatabasePool(path: directory.appending(path: "Delegaete.sqlite").path, configuration: configuration)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in try db.execute(sql: Self.schema) }
        try migrator.migrate(database)
    }

    public static func timestamp() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    public func recover() async throws {
        try await database.write { db in
            let now = Self.timestamp()
            try db.execute(sql: "UPDATE generation SET state = 'interrupted', ended_at = max(started_at, ?) WHERE state = 'running'",
                           arguments: [now])
            try db.execute(sql: """
                UPDATE session SET state = 'interrupted', ended_at = max(started_at, ?), auto_enabled = 0
                WHERE state IN ('starting', 'active', 'paused', 'ending')
                """, arguments: [now])
        }
        let pending = try await database.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM session WHERE deletion_pending = 1")
        }
        for id in pending {
            guard let sessionID = UUID(uuidString: id) else { continue }
            try await deleteSession(sessionID)
        }
        try await AttachmentStore(store: self).finishDeletions()
        try await reconcileAttachments()
    }

    public func history() async throws -> [StoredSession] {
        try await database.read { db in
            try StoredSession.fetchAll(db, sql: """
                SELECT * FROM session WHERE deletion_pending = 0 AND state IN ('ended', 'interrupted')
                ORDER BY started_at DESC, id DESC
                """)
        }
    }

    public func deleteSession(_ id: UUID) async throws {
        let key = id.uuidString
        let marked = try await database.write { db in
            try db.execute(sql: """
                UPDATE session SET deletion_pending = 1 WHERE id = ? AND state IN ('ended', 'interrupted')
                """, arguments: [key])
            return db.changesCount > 0
        }
        guard marked else { return }
        let directory = attachmentDirectory.appending(path: key, directoryHint: .isDirectory)
        do {
            try FileManager.default.removeItem(at: directory)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // No attachment files remain.
        }
        try await database.write { db in
            try db.execute(sql: "DELETE FROM session WHERE id = ? AND deletion_pending = 1", arguments: [key])
        }
        try await database.writeWithoutTransaction { db in
            _ = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    private func reconcileAttachments() async throws {
        let rows = try await database.read { db in
            try Row.fetchAll(db, sql: "SELECT id, session_id, image_path, preview_path FROM attachment").map { row in
                (id: row["id"] as String, session: row["session_id"] as String,
                 image: row["image_path"] as String, preview: row["preview_path"] as String)
            }
        }
        var known: Set<String> = []
        var missing: [String] = []
        for (id, session, image, preview) in rows {
            guard UUID(uuidString: session) != nil, UUID(uuidString: id) != nil,
                  image == "\(id).jpg", preview == "\(id)-preview.jpg" else {
                missing.append(id)
                continue
            }
            let files = [image, preview].map { "\(session)/\($0)" }
            known.formUnion(files)
            if files.contains(where: { !FileManager.default.fileExists(atPath: attachmentDirectory.appending(path: $0).path) }) {
                missing.append(id)
            }
        }
        let fs = FileManager.default
        for folder in try fs.contentsOfDirectory(at: attachmentDirectory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let session = folder.lastPathComponent
            guard values.isDirectory == true, values.isSymbolicLink != true, UUID(uuidString: session) != nil else {
                try fs.removeItem(at: folder)
                continue
            }
            for file in try fs.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                if !known.contains("\(session)/\(file.lastPathComponent)") {
                    try fs.removeItem(at: file)
                }
            }
        }
        let missingIDs = missing
        try await database.write { db in
            for id in missingIDs {
                try db.execute(sql: "UPDATE attachment SET state = 'missing' WHERE id = ?", arguments: [id])
            }
        }
    }

    public static func appendEvent(_ db: Database, sessionId: UUID, type: String,
                                   payload: JSONValue) throws -> SessionMessage {
        let key = sessionId.uuidString
        guard let seq = try Int64.fetchOne(db, sql: """
            UPDATE session SET last_seq = last_seq + 1 WHERE id = ? RETURNING last_seq
            """, arguments: [key]) else {
            throw ServiceError("unknown_session", "The session is no longer available.")
        }
        let event = SessionMessage(type: type, sessionId: sessionId, seq: seq, payload: payload)
        let body = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        try db.execute(sql: "INSERT INTO session_event VALUES (?, ?, ?, ?)", arguments: [key, seq, type, body])
        try db.execute(sql: "DELETE FROM session_event WHERE session_id = ? AND seq <= ?", arguments: [key, seq - 2000])
        return event
    }
}
