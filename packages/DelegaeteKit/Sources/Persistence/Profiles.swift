import Foundation
import GRDB

public struct StoredProfile: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let folderBookmark: Data
}

public extension SessionStore {
    func profiles() async throws -> [StoredProfile] {
        try await database.read { db in
            try Row.fetchAll(db, sql: "SELECT id,name,folder_bookmark FROM profile ORDER BY name COLLATE NOCASE,id")
                .compactMap { row in
                    guard let id = UUID(uuidString: row["id"] as String) else { return nil }
                    return StoredProfile(id: id, name: row["name"], folderBookmark: row["folder_bookmark"])
                }
        }
    }

    func removeProfile(_ id: UUID) async throws {
        try await database.write { db in
            try db.execute(sql: "DELETE FROM profile WHERE id=?", arguments: [id.uuidString])
        }
    }
}
