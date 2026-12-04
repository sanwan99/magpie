import Foundation
import GRDB

struct PinnedCollectionChange: Sendable {
    let before: [ClipRecord]
    let after: [ClipRecord]
    let orderBefore: [String]
    let orderAfter: [String]
    let focusID: String
}

struct PinnedClipMerge: Sendable {
    let originalTarget: ClipRecord
    let originalSource: ClipRecord
    let mergedTarget: ClipRecord
    let change: PinnedCollectionChange
    var targetID: String { mergedTarget.id }
}

enum PinnedClipMergeError: Error, Equatable {
    case sameClip, missingClip, notPinned, unsupportedType, invalidPayload
    case changedSinceMerge, storageFailure, notGroup
}

extension ClipRepository {
    static let favoriteOrdering = "favorite_order IS NULL, favorite_order ASC, created_at DESC, id ASC"

    func mergePinned(sourceID: String, into targetID: String) throws -> PinnedClipMerge {
        guard sourceID != targetID else { throw PinnedClipMergeError.sameClip }
        return try favoritesWrite { db in
            let target = try pinnedRecord(targetID, db: db)
            var source = try pinnedRecord(sourceID, db: db)
            let originalSource = source
            var parts = try partsForMerge(target) + partsForMerge(source)
            var memberIDs = Set<String>()
            parts = parts.map { part in
                memberIDs.insert(part.id).inserted ? part : ClipGroupPart(id: UUID().uuidString, original: part.original)
            }
            var change = try FavoriteMutation(db)
            let merged = try composing(target, parts: parts)
            try change.store(merged, db: db)
            source.pinned = false
            source.favoriteOrder = nil
            try change.store(source, db: db)
            try setFavoriteOrder(change.orderBefore.filter { $0 != sourceID }, db: db)
            let result = try change.finish(focusID: targetID, db: db)
            let saved = try ClipRecord.fetchOne(db, key: targetID)!
            return PinnedClipMerge(originalTarget: target, originalSource: originalSource,
                                   mergedTarget: saved, change: result)
        }
    }

    /// partID 为空时全部拆分；否则只移出指定成员。
    func splitPinnedGroup(groupID: String, partID: String? = nil) throws -> PinnedCollectionChange {
        try favoritesWrite { db in
            var group = try pinnedRecord(groupID, db: db)
            let parts = try groupMembers(group)
            let selected = partID.map { id in parts.filter { $0.id == id } } ?? parts
            guard !selected.isEmpty else { throw PinnedClipMergeError.missingClip }
            let remaining = parts.filter { part in !selected.contains { $0.id == part.id } }
            var change = try FavoriteMutation(db)
            let position = change.orderBefore.firstIndex(of: groupID)!
            var restoredIDs: [String] = []
            for part in selected {
                let restored = try restoring(part.original, excluding: groupID, db: db)
                try change.store(restored, db: db)
                restoredIDs.append(restored.id)
            }
            var order = change.orderBefore
            if remaining.isEmpty {
                group.pinned = false
                group.favoriteOrder = nil
                try change.store(group, db: db)
                order.replaceSubrange(position...position, with: restoredIDs)
            } else {
                if remaining.count == 1 {
                    let id = group.id
                    group = remaining[0].original
                    group.id = id
                    group.pinned = true
                    group.groupParts = nil
                } else {
                    group = try composing(group, parts: remaining)
                }
                try change.store(group, db: db)
                order.insert(contentsOf: restoredIDs, at: position + 1)
            }
            try setFavoriteOrder(order, db: db)
            return try change.finish(focusID: restoredIDs[0], db: db)
        }
    }

    func movePinned(sourceID: String, relativeTo targetID: String, after: Bool) throws -> PinnedCollectionChange {
        guard sourceID != targetID else { throw PinnedClipMergeError.sameClip }
        return try favoritesWrite { db in
            _ = try pinnedRecord(sourceID, db: db)
            _ = try pinnedRecord(targetID, db: db)
            let change = try FavoriteMutation(db)
            var order = change.orderBefore.filter { $0 != sourceID }
            let index = order.firstIndex(of: targetID)!
            order.insert(sourceID, at: index + (after ? 1 : 0))
            try setFavoriteOrder(order, db: db)
            return try change.finish(focusID: sourceID, db: db)
        }
    }

    func updatePinnedPartNote(groupID: String, partID: String, note: String) throws -> PinnedCollectionChange {
        try favoritesWrite { db in
            let group = try pinnedRecord(groupID, db: db)
            var parts = try groupMembers(group)
            guard let index = parts.firstIndex(where: { $0.id == partID }) else {
                throw PinnedClipMergeError.missingClip
            }
            parts[index].original.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
            var change = try FavoriteMutation(db)
            try change.store(composing(group, parts: parts), db: db)
            return try change.finish(focusID: groupID, db: db)
        }
    }

    func movePinnedPart(groupID: String, partID: String, relativeTo targetPartID: String,
                        after: Bool) throws -> PinnedCollectionChange {
        guard partID != targetPartID else { throw PinnedClipMergeError.sameClip }
        return try favoritesWrite { db in
            let group = try pinnedRecord(groupID, db: db)
            var parts = try groupMembers(group)
            guard let from = parts.firstIndex(where: { $0.id == partID }),
                  parts.contains(where: { $0.id == targetPartID }) else {
                throw PinnedClipMergeError.missingClip
            }
            let part = parts.remove(at: from)
            parts.insert(part, at: parts.firstIndex(where: { $0.id == targetPartID })! + (after ? 1 : 0))
            var change = try FavoriteMutation(db)
            try change.store(composing(group, parts: parts), db: db)
            return try change.finish(focusID: groupID, db: db)
        }
    }

    func undoPinnedMerge(_ merge: PinnedClipMerge) throws { try undoCollectionChange(merge.change) }

    func undoCollectionChange(_ change: PinnedCollectionChange) throws {
        try favoritesWrite { db in
            guard try favoriteIDs(db) == change.orderAfter else { throw PinnedClipMergeError.changedSinceMerge }
            for expected in change.after {
                guard try ClipRecord.fetchOne(db, key: expected.id) == expected else {
                    throw PinnedClipMergeError.changedSinceMerge
                }
            }
            let existingIDs = Set(change.before.map(\.id))
            for created in change.after where !existingIDs.contains(created.id) {
                try db.execute(sql: "DELETE FROM clips_fts WHERE clip_id = ?", arguments: [created.id])
                try db.execute(sql: "DELETE FROM clips WHERE id = ?", arguments: [created.id])
            }
            for var original in change.before {
                try original.save(db)
                try syncFavoriteFTS(original, db: db)
            }
            try setFavoriteOrder(change.orderBefore, db: db)
        }
    }

    private func favoritesWrite<T>(_ action: (GRDB.Database) throws -> T) throws -> T {
        do { return try database.dbQueue.write(action) }
        catch let error as PinnedClipMergeError { throw error }
        catch { throw PinnedClipMergeError.storageFailure }
    }

    private func pinnedRecord(_ id: String, db: GRDB.Database) throws -> ClipRecord {
        guard let record = try ClipRecord.fetchOne(db, key: id) else { throw PinnedClipMergeError.missingClip }
        guard record.pinned else { throw PinnedClipMergeError.notPinned }
        return record
    }

    private func partsForMerge(_ record: ClipRecord) throws -> [ClipGroupPart] {
        _ = try favoriteBody(record)
        if record.groupParts != nil { return try groupMembers(record) }
        return [ClipGroupPart(id: UUID().uuidString, original: record)]
    }

    private func groupMembers(_ record: ClipRecord) throws -> [ClipGroupPart] {
        guard let data = record.groupParts else { throw PinnedClipMergeError.notGroup }
        guard let parts = try? JSONDecoder().decode([ClipGroupPart].self, from: data), parts.count >= 2,
              Set(parts.map(\.id)).count == parts.count else { throw PinnedClipMergeError.invalidPayload }
        for part in parts {
            guard part.original.groupParts == nil else { throw PinnedClipMergeError.invalidPayload }
            _ = try favoriteBody(part.original)
        }
        return parts
    }

    private func composing(_ target: ClipRecord, parts: [ClipGroupPart]) throws -> ClipRecord {
        var result = target
        let body = try parts.map { try favoriteBody($0.original) }.joined(separator: "\n\n---\n\n")
        if target.type == ClipType.code.rawValue {
            let lang = try JSONDecoder().decode(CodePayload.self, from: target.payload).lang
            result.payload = try JSONEncoder().encode(CodePayload(body: body, lang: lang))
        } else {
            result.payload = try JSONEncoder().encode(TextPayload(body: body))
        }
        result.groupParts = try JSONEncoder().encode(parts)
        result.note = parts.map(\.original.note).filter { !$0.isEmpty }.joined(separator: "\n\n---\n\n")
        return result
    }

    private func restoring(_ snapshot: ClipRecord, excluding groupID: String, db: GRDB.Database) throws -> ClipRecord {
        // 已重新收藏或修改过的原历史不会被覆盖，恢复为独立副本。
        if snapshot.id != groupID, var existing = try ClipRecord.fetchOne(db, key: snapshot.id),
           !existing.pinned, existing.groupParts == nil, existing.type == snapshot.type,
           existing.payload == snapshot.payload, existing.note == snapshot.note,
           existing.title == snapshot.title, existing.tags == snapshot.tags, existing.app == snapshot.app {
            existing.pinned = true
            return existing
        }
        var restored = snapshot
        restored.id = UUID().uuidString
        restored.pinned = true
        restored.favoriteOrder = nil
        restored.groupParts = nil
        return restored
    }
}

private func favoriteIDs(_ db: GRDB.Database) throws -> [String] {
    try String.fetchAll(db, sql: "SELECT id FROM clips WHERE pinned = 1 ORDER BY \(ClipRepository.favoriteOrdering)")
}

private func setFavoriteOrder(_ ids: [String], db: GRDB.Database) throws {
    for (rank, id) in ids.enumerated() {
        try db.execute(sql: "UPDATE clips SET favorite_order = ? WHERE id = ? AND pinned = 1", arguments: [rank, id])
    }
}

private func favoriteBody(_ record: ClipRecord) throws -> String {
    switch record.type {
    case ClipType.text.rawValue:
        guard let p = try? JSONDecoder().decode(TextPayload.self, from: record.payload) else { throw PinnedClipMergeError.invalidPayload }
        return p.body
    case ClipType.code.rawValue:
        guard let p = try? JSONDecoder().decode(CodePayload.self, from: record.payload) else { throw PinnedClipMergeError.invalidPayload }
        return p.body
    default: throw PinnedClipMergeError.unsupportedType
    }
}

private func syncFavoriteFTS(_ record: ClipRecord, db: GRDB.Database) throws {
    let body = try favoriteBody(record)
    let tags = (try? JSONDecoder().decode([String].self, from: Data(record.tags.utf8)))?.joined(separator: " ") ?? ""
    try db.execute(sql: "DELETE FROM clips_fts WHERE clip_id = ?", arguments: [record.id])
    try db.execute(sql: "INSERT INTO clips_fts (clip_id, title, body, tags) VALUES (?, ?, ?, ?)",
                   arguments: [record.id, record.title ?? "", body, tags])
    try db.execute(sql: "UPDATE clips SET fts_rowid = ?, payload_hash = ? WHERE id = ?",
                   arguments: [db.lastInsertedRowID, ClipRepository.payloadHash(record.payload), record.id])
}

private struct FavoriteMutation {
    let orderBefore: [String]
    private var before: [String: ClipRecord] = [:]
    private var touched: Set<String> = []

    init(_ db: GRDB.Database) throws { orderBefore = try favoriteIDs(db) }

    mutating func store(_ record: ClipRecord, db: GRDB.Database) throws {
        if touched.insert(record.id).inserted, let original = try ClipRecord.fetchOne(db, key: record.id) {
            before[record.id] = original
        }
        var saved = record
        try saved.save(db)
        try syncFavoriteFTS(saved, db: db)
    }

    func finish(focusID: String, db: GRDB.Database) throws -> PinnedCollectionChange {
        let after = try touched.sorted().compactMap { try ClipRecord.fetchOne(db, key: $0) }
        return PinnedCollectionChange(before: Array(before.values), after: after,
                                      orderBefore: orderBefore, orderAfter: try favoriteIDs(db), focusID: focusID)
    }
}
