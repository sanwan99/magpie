import Foundation
import GRDB

/// Persistent representation of a clip. Mirrors the `clips` table 1:1.
/// `tags` is JSON-encoded `[String]`; `payload` is the per-type JSON struct from `ClipPayload.swift`.
struct ClipRecord: Codable, FetchableRecord, MutablePersistableRecord, Equatable, Sendable {
    var id: String
    var type: String          // ClipType.rawValue
    var app: String?
    var createdAt: Double     // unix timestamp (seconds), matches the REAL column
    var pinned: Bool
    var tags: String          // JSON array of strings
    var note: String          // User note for pinned clips; empty when unused
    var title: String?
    var payload: Data         // JSON-encoded payload struct
    var favoriteOrder: Int64? = nil
    var groupParts: Data? = nil

    static let databaseTableName = "clips"

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case app
        case createdAt = "created_at"
        case pinned
        case tags
        case note
        case title
        case payload
        case favoriteOrder = "favorite_order"
        case groupParts = "group_parts"
    }

    var createdAtDate: Date {
        Date(timeIntervalSince1970: createdAt)
    }
}

/// 组合持有成员快照，原历史被清理后仍可恢复正文和备注。
struct ClipGroupPart: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var original: ClipRecord

    var body: String {
        switch original.type {
        case ClipType.text.rawValue:
            return (try? JSONDecoder().decode(TextPayload.self, from: original.payload))?.body ?? ""
        case ClipType.code.rawValue:
            return (try? JSONDecoder().decode(CodePayload.self, from: original.payload))?.body ?? ""
        default: return ""
        }
    }
}
