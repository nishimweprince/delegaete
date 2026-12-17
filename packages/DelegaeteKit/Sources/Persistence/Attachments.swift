import CryptoKit
import Domain
import Foundation
import GRDB

public struct AttachmentRecord: Identifiable, Sendable {
    public let id: UUID
    public let sessionId: UUID
    public let ocr: String
    public let digest: String
    public let state: String
}

public struct AttachmentContent: Sendable {
    public let record: AttachmentRecord
    public let image: Data
    public let preview: Data
}

public struct AttachmentApproval: Sendable {
    public let id: UUID
    public let ocrOnly: Bool

    public init(id: UUID, ocrOnly: Bool) {
        self.id = id
        self.ocrOnly = ocrOnly
    }
}

public actor AttachmentStore {
    private let store: SessionStore

    public init(store: SessionStore) { self.store = store }

    public func insert(sessionId: UUID, image: Data, preview: Data, ocr: String) async throws -> AttachmentRecord {
        guard image.count <= 2 * 1024 * 1024, preview.count <= 512 * 1024 else {
            throw ServiceError("attachment_size", "The screenshot exceeds the file size limit.")
        }
        let id = UUID()
        let hash = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        let directory = folder(sessionId)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let imageName = "\(id.uuidString).jpg"
        let previewName = "\(id.uuidString)-preview.jpg"
        let imageURL = directory.appending(path: imageName)
        let previewURL = directory.appending(path: previewName)
        do {
            try image.write(to: imageURL, options: .atomic)
            try preview.write(to: previewURL, options: .atomic)
            try await store.database.write { db in
                try db.execute(sql: """
                    INSERT INTO attachment(id,session_id,image_path,preview_path,ocr_text,content_hash,state,created_at)
                    SELECT ?,id,?,?,?,?,'review',? FROM session WHERE id=? AND state IN ('active','paused') AND deletion_pending=0
                    """, arguments: [id.uuidString, imageName, previewName, ocr, hash,
                                     SessionStore.timestamp(), sessionId.uuidString])
                guard db.changesCount == 1 else { throw ServiceError("session_unavailable", "The session is unavailable.") }
            }
        } catch {
            try? files.removeItem(at: imageURL)
            try? files.removeItem(at: previewURL)
            throw error
        }
        return AttachmentRecord(id: id, sessionId: sessionId, ocr: ocr, digest: hash, state: "review")
    }

    public func approve(_ id: UUID, sessionId: UUID, ocrOnly: Bool) async throws {
        try await store.database.write { db in
            try Self.approve(.init(id: id, ocrOnly: ocrOnly), sessionId: sessionId, in: db)
        }
    }

    public static func approve(_ approval: AttachmentApproval, sessionId: UUID, in db: Database) throws {
        try db.execute(sql: """
            UPDATE attachment SET state=? WHERE id=? AND session_id=? AND state IN ('review','ready','ready_ocr')
            """, arguments: [approval.ocrOnly ? "ready_ocr" : "ready", approval.id.uuidString, sessionId.uuidString])
        guard db.changesCount == 1 else { throw ServiceError("attachment_unavailable", "The screenshot is unavailable.") }
    }

    public func records(sessionId: UUID) async throws -> [AttachmentRecord] {
        try await store.database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM attachment WHERE session_id=? AND state <> 'deleting' ORDER BY created_at,id
                """, arguments: [sessionId.uuidString]).compactMap { row in
                    guard let id = UUID(uuidString: row["id"] as String) else { return nil }
                    return AttachmentRecord(id: id, sessionId: sessionId, ocr: row["ocr_text"],
                                            digest: row["content_hash"], state: row["state"])
                }
        }
    }

    public func load(_ id: UUID, sessionId: UUID) async throws -> AttachmentContent {
        let record = try await store.database.read { db -> AttachmentRecord? in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT * FROM attachment WHERE id=? AND session_id=? AND state IN ('review','ready','ready_ocr')
                """, arguments: [id.uuidString, sessionId.uuidString]) else { return nil }
            return AttachmentRecord(id: id, sessionId: sessionId, ocr: row["ocr_text"], digest: row["content_hash"], state: row["state"])
        }
        guard let record else { throw ServiceError("attachment_unavailable", "The screenshot is unavailable.") }
        let directory = folder(sessionId)
        let image = try Data(contentsOf: directory.appending(path: "\(id.uuidString).jpg"))
        let preview = try Data(contentsOf: directory.appending(path: "\(id.uuidString)-preview.jpg"))
        let digest = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        guard digest == record.digest else { throw ServiceError("attachment_changed", "The saved screenshot changed.") }
        return AttachmentContent(record: record, image: image, preview: preview)
    }

    public func delete(_ id: UUID, sessionId: UUID) async throws {
        let marked = try await store.database.write { db in
            try db.execute(sql: "UPDATE attachment SET state='deleting',ocr_text='' WHERE id=? AND session_id=?",
                           arguments: [id.uuidString, sessionId.uuidString])
            return db.changesCount == 1
        }
        guard marked else { return }
        try await removeFilesAndRecord(id, sessionId: sessionId)
    }

    func finishDeletions() async throws {
        let targets = try await store.database.read { db in
            try Row.fetchAll(db, sql: "SELECT id,session_id FROM attachment WHERE state='deleting'").compactMap { row -> (UUID, UUID)? in
                guard let id = UUID(uuidString: row["id"] as String),
                      let session = UUID(uuidString: row["session_id"] as String) else { return nil }
                return (id, session)
            }
        }
        for (id, session) in targets { try await removeFilesAndRecord(id, sessionId: session) }
    }

    private func removeFilesAndRecord(_ id: UUID, sessionId: UUID) async throws {
        let directory = folder(sessionId)
        for name in ["\(id.uuidString).jpg", "\(id.uuidString)-preview.jpg"] {
            do { try FileManager.default.removeItem(at: directory.appending(path: name)) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
        try await store.database.write { db in
            try db.execute(sql: "DELETE FROM attachment WHERE id=? AND session_id=? AND state='deleting'",
                           arguments: [id.uuidString, sessionId.uuidString])
        }
        try await store.database.writeWithoutTransaction { db in
            _ = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    private func folder(_ id: UUID) -> URL {
        store.attachmentDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }
}
