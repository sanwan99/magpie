import AppKit
import GRDB
private typealias Database = Magpie.Database
import SwiftUI
import XCTest
@testable import Magpie

final class FavoriteCollectionTests: XCTestCase {
    private var database: Database!
    private var repository: ClipRepository!

    override func setUpWithError() throws {
        database = Database.makeInMemoryForTests()
        repository = ClipRepository(database: database)
    }

    func testGroupAndNotesSurviveReopeningDatabase() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clips.sqlite")
        var targetID = ""
        do {
            let first = try Database.openForTests(at: url)
            let repo = ClipRepository(database: first)
            let target = try seed("target", note: "target note", database: first)
            let source = try seed("source", note: "source note", database: first)
            targetID = target.id
            _ = try repo.mergePinned(sourceID: source.id, into: target.id)
        }
        let reopened = try Database.openForTests(at: url)
        let repo = ClipRepository(database: reopened)
        let group = try XCTUnwrap(repo.search(SearchQueryParser.parse("", pinnedOnly: true)).first)
        XCTAssertEqual(group.id, targetID)
        let members = try parts(group)
        XCTAssertEqual(members.map(\.original.note), ["target note", "source note"])
        _ = try repo.splitPinnedGroup(groupID: group.id)
        let restored = try repo.search(SearchQueryParser.parse("", pinnedOnly: true))
        XCTAssertEqual(restored.map(body), ["target", "source"])
        XCTAssertEqual(restored.map(\.note), ["target note", "source note"])
    }

    func testMigrationPreservesLegacyTextWithoutGuessingMembers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("legacy.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path)
            try queue.write { db in
                try db.execute(sql: """
                    CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
                    INSERT INTO grdb_migrations VALUES ('v1_initial'), ('v2_snippets'), ('v3_clip_notes');
                    CREATE TABLE clips (id TEXT PRIMARY KEY, type TEXT NOT NULL, app TEXT,
                        created_at REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,
                        tags TEXT NOT NULL DEFAULT '[]', title TEXT, payload BLOB NOT NULL,
                        note TEXT NOT NULL DEFAULT '');
                    CREATE VIRTUAL TABLE clips_fts USING fts5(clip_id UNINDEXED, title, body, tags);
                    """)
                let payload = try JSONEncoder().encode(TextPayload(body: "legacy\n\n---\n\ntext"))
                try db.execute(sql: "INSERT INTO clips VALUES ('legacy','text',NULL,1,1,'[]','legacy',?,'kept note')", arguments: [payload])
            }
        }
        let migrated = try Database.openForTests(at: url)
        let record = try XCTUnwrap(ClipRepository(database: migrated).recent().first)
        XCTAssertEqual(body(record), "legacy\n\n---\n\ntext")
        XCTAssertEqual(record.note, "kept note")
        XCTAssertNil(record.groupParts)
        XCTAssertNil(record.favoriteOrder)
        _ = try Database.openForTests(at: url)
        let count = try migrated.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM grdb_migrations WHERE identifier='v4_favorite_groups'") }
        XCTAssertEqual(count, 1)
    }

    func testSplittingRestoresLiteralSeparatorsAndMetadataAtGroupPosition() throws {
        let first = try seed("first", order: 0)
        let target = try seed("target\n\n---\n\ninside", note: "target note", order: 1)
        let source = try seed("source", note: "source note", order: 2)
        let last = try seed("last", order: 3)
        _ = try repository.mergePinned(sourceID: source.id, into: target.id)
        _ = try repository.splitPinnedGroup(groupID: target.id)
        let result = try pinned()
        XCTAssertEqual(result.map(body), [body(first), body(target), body(source), body(last)])
        XCTAssertEqual(result[1].note, target.note)
        XCTAssertEqual(result[1].app, target.app)
        XCTAssertEqual(result[1].tags, target.tags)
        XCTAssertEqual(result[1].createdAt, target.createdAt)
        XCTAssertEqual(result[2].id, source.id)
    }

    func testDetachFirstPartFromThreeKeepsOtherPartsAndTheirNotes() throws {
        let a = try seed("A", note: "note A", order: 0)
        let b = try seed("B", note: "note B", order: 1)
        let c = try seed("C", note: "note C", order: 2)
        let firstMerge = try repository.mergePinned(sourceID: b.id, into: a.id)
        let originalMemberIDs = try parts(firstMerge.mergedTarget).map(\.id)
        let merge = try repository.mergePinned(sourceID: c.id, into: a.id)
        XCTAssertEqual(Array(try parts(merge.mergedTarget).prefix(2).map(\.id)), originalMemberIDs)
        let member = try parts(merge.mergedTarget)[0]
        let change = try repository.splitPinnedGroup(groupID: a.id, partID: member.id)
        let result = try pinned()
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(try parts(result[0]).map(\.original.note), ["note B", "note C"])
        XCTAssertEqual(body(result[1]), "A")
        XCTAssertEqual(result[1].note, "note A")
        XCTAssertEqual(change.focusID, result[1].id)
        try repository.undoCollectionChange(change)
        XCTAssertEqual(try parts(pinned()[0]).count, 3)
    }

    func testDetachOneOfTwoCollapsesRemainingGroup() throws {
        let a = try seed("A", note: "note A", order: 0)
        let b = try seed("B", note: "note B", order: 1)
        let merge = try repository.mergePinned(sourceID: b.id, into: a.id)
        _ = try repository.splitPinnedGroup(groupID: a.id, partID: parts(merge.mergedTarget)[1].id)
        let result = try pinned()
        XCTAssertEqual(result.map(body), ["A", "B"])
        XCTAssertTrue(result.allSatisfy { $0.groupParts == nil })
        XCTAssertEqual(result.map(\.note), ["note A", "note B"])
    }

    func testEditedMemberNotesAndOrderSurviveSplit() throws {
        let a = try seed("A", note: "note A", order: 0)
        let b = try seed("B", note: "note B", order: 1)
        let merge = try repository.mergePinned(sourceID: b.id, into: a.id)
        let members = try parts(merge.mergedTarget)
        _ = try repository.updatePinnedPartNote(groupID: a.id, partID: members[1].id, note: "  edited B  ")
        _ = try repository.movePinnedPart(groupID: a.id, partID: members[1].id, relativeTo: members[0].id, after: false)
        let group = try XCTUnwrap(pinned().first)
        XCTAssertEqual(body(group), "B\n\n---\n\nA")
        XCTAssertEqual(group.note, "edited B\n\n---\n\nnote A")
        XCTAssertEqual(try repository.search(SearchQueryParser.parse("edited", pinnedOnly: true)).map(\.id), [a.id])
        _ = try repository.splitPinnedGroup(groupID: a.id)
        let result = try pinned()
        XCTAssertEqual(result.map(body), ["B", "A"])
        XCTAssertEqual(result.map(\.note), ["edited B", "note A"])
        let originalHistory = try XCTUnwrap(repository.recent().first { $0.id == b.id })
        XCTAssertEqual(originalHistory.note, "note B")
        XCTAssertFalse(originalHistory.pinned)
    }

    func testSnapshotsRestoreAfterSourceHistoryHasBeenCleaned() throws {
        let a = try seed("A", note: "note A")
        let b = try seed("B", note: "note B")
        _ = try repository.mergePinned(sourceID: b.id, into: a.id)
        try database.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM clips_fts WHERE clip_id IN (SELECT id FROM clips WHERE pinned=0)")
            try db.execute(sql: "DELETE FROM clips WHERE pinned=0")
        }
        _ = try ClipRepository(database: database).splitPinnedGroup(groupID: a.id)
        XCTAssertEqual(try pinned().map(body), ["A", "B"])
        XCTAssertEqual(try pinned().map(\.note), ["note A", "note B"])
    }

    func testSplitDoesNotOverwriteAnEditedOrRepinnedSource() throws {
        let a = try seed("A", note: "note A")
        let b = try seed("B", note: "old note B")
        _ = try repository.mergePinned(sourceID: b.id, into: a.id)
        try repository.updateNote(clipId: b.id, note: "new history note")
        try repository.togglePin(clipId: b.id)
        _ = try repository.splitPinnedGroup(groupID: a.id)
        let result = try pinned()
        let original = try XCTUnwrap(result.first { $0.id == b.id })
        XCTAssertEqual(original.note, "new history note")
        XCTAssertTrue(result.contains { body($0) == "B" && $0.note == "old note B" && $0.id != b.id })
    }

    func testMergingTwoGroupsFlattensMembersWithoutLosingNotes() throws {
        let a = try seed("A", note: "note A", order: 0)
        let b = try seed("B", note: "note B", order: 1)
        let c = try seed("C", note: "note C", order: 2)
        let d = try seed("D", note: "note D", order: 3)
        _ = try repository.mergePinned(sourceID: b.id, into: a.id)
        _ = try repository.mergePinned(sourceID: d.id, into: c.id)
        let merged = try repository.mergePinned(sourceID: c.id, into: a.id)
        let members = try parts(merged.mergedTarget)
        XCTAssertEqual(members.map(\.body), ["A", "B", "C", "D"])
        XCTAssertEqual(members.map(\.original.note), ["note A", "note B", "note C", "note D"])
        XCTAssertTrue(members.allSatisfy { $0.original.groupParts == nil })
        _ = try repository.splitPinnedGroup(groupID: a.id)
        XCTAssertEqual(try pinned().map(body), ["A", "B", "C", "D"])
    }

    func testManualOrderSurvivesRecopyAndCanBeUndone() throws {
        let a = try seed("A", order: 0)
        let b = try seed("B", order: 1)
        let c = try seed("C", order: 2)
        let move = try repository.movePinned(sourceID: c.id, relativeTo: a.id, after: false)
        XCTAssertEqual(try pinned().map(\.id), [c.id, a.id, b.id])
        try repository.insert(DetectedClip(type: .text, app: b.app, title: b.title, payload: b.payload, searchText: "B"))
        XCTAssertEqual(try pinned().map(\.id), [c.id, a.id, b.id])
        try repository.undoCollectionChange(move)
        XCTAssertEqual(try pinned().map(\.id), [a.id, b.id, c.id])
    }

    func testNonTextFavoritesCanReorderWithoutBeingMerged() throws {
        let a = try seed("A", order: 0)
        let file = try seed("file", order: 1)
        try database.dbQueue.write { db in
            let payload = try JSONEncoder().encode(FilePayload(path: "/tmp/example.txt", kind: "txt", sizeKB: 1))
            try db.execute(sql: "UPDATE clips SET type='file', payload=? WHERE id=?", arguments: [payload, file.id])
        }
        _ = try repository.movePinned(sourceID: file.id, relativeTo: a.id, after: false)
        XCTAssertEqual(try pinned().map(\.id), [file.id, a.id])
        XCTAssertThrowsError(try repository.mergePinned(sourceID: file.id, into: a.id))
        XCTAssertEqual(try pinned().map(\.id), [file.id, a.id])
    }

    func testUndoSplitRestoresGroupAndFTSWithoutDeletingOriginalHistory() throws {
        let a = try seed("targettoken", note: "note A", order: 0)
        let b = try seed("sourcetoken", note: "note B", order: 1)
        let merged = try repository.mergePinned(sourceID: b.id, into: a.id)
        let change = try repository.splitPinnedGroup(groupID: a.id)
        try repository.undoCollectionChange(change)
        XCTAssertEqual(try pinned().map(\.id), [a.id])
        XCTAssertEqual(try pinned()[0], merged.mergedTarget)
        XCTAssertEqual(try repository.count(), 2)
        XCTAssertEqual(try repository.search(SearchQueryParser.parse("sourcetoken", pinnedOnly: true)).map(\.id), [a.id])
    }

    func testInvalidGroupAndAggregateNoteWritesAreRejected() throws {
        let a = try seed("A")
        let b = try seed("B")
        _ = try repository.mergePinned(sourceID: b.id, into: a.id)
        XCTAssertThrowsError(try repository.updateNote(clipId: a.id, note: "overwrite every note"))
        let before = try XCTUnwrap(pinned().first)
        XCTAssertThrowsError(try repository.splitPinnedGroup(groupID: a.id, partID: "missing"))
        XCTAssertEqual(try pinned()[0], before)
        try database.dbQueue.write { try $0.execute(sql: "UPDATE clips SET group_parts = ? WHERE id = ?", arguments: [Data("broken".utf8), a.id]) }
        XCTAssertThrowsError(try repository.splitPinnedGroup(groupID: a.id))
    }

    private func seed(_ body: String, note: String = "", order: Int64? = nil,
                      database target: Database? = nil) throws -> ClipRecord {
        var record = ClipRecord(id: UUID().uuidString, type: "text", app: "test.fixture", createdAt: 100,
                                pinned: true, tags: "[\"fixture\"]", note: note, title: body,
                                payload: try JSONEncoder().encode(TextPayload(body: body)), favoriteOrder: order)
        try (target ?? database!).dbQueue.write { db in
            try record.insert(db)
            try db.execute(sql: "INSERT INTO clips_fts (clip_id,title,body,tags) VALUES (?,?,?,?)",
                           arguments: [record.id, record.title, body, "fixture"])
        }
        return record
    }

    private func pinned() throws -> [ClipRecord] { try repository.search(SearchQueryParser.parse("", pinnedOnly: true)) }
    private func body(_ record: ClipRecord) -> String { (try? JSONDecoder().decode(TextPayload.self, from: record.payload))?.body ?? "" }
    private func parts(_ record: ClipRecord) throws -> [ClipGroupPart] {
        try JSONDecoder().decode([ClipGroupPart].self, from: XCTUnwrap(record.groupParts))
    }
}

@MainActor
final class FavoriteCollectionUITests: XCTestCase {
    func testViewModelReloadsGroupNotesSplitsAndUndoesAtSameFocus() async throws {
        let db = Database.makeInMemoryForTests()
        let repo = ClipRepository(database: db)
        var ids: [String] = []
        for body in ["A", "B", "C"] {
            try repo.insert(DetectedClip(type: .text, app: "test.fixture", title: body,
                                        payload: JSONEncoder().encode(TextPayload(body: body)), searchText: body))
            let record = try XCTUnwrap(repo.recent().first)
            ids.append(record.id)
            try repo.togglePin(clipId: record.id)
            try repo.updateNote(clipId: record.id, note: "note " + body)
        }
        let model = ClipsViewModel(repository: repo)
        model.pinnedOnly = true
        try await waitUntil { model.clips.count == 3 }
        XCTAssertTrue(model.movePinnedClip(sourceID: ids[0], relativeTo: ids[2], after: false))
        try await waitUntil { !model.isMergingClips && model.clips.first?.id == ids[0] }
        XCTAssertTrue(model.mergePinnedClip(sourceID: ids[1], into: ids[0]))
        try await waitUntil { model.clips.count == 2 && model.focusedClip?.isGroup == true }

        let reloaded = ClipsViewModel(repository: repo)
        reloaded.pinnedOnly = true
        try await waitUntil { reloaded.clips.count == 2 }
        XCTAssertTrue(reloaded.canSplitFocused)
        XCTAssertFalse(reloaded.canUndoMerge)
        let part = try XCTUnwrap(reloaded.focusedClip?.parts.last)
        reloaded.updateGroupPartNote(groupID: ids[0], partID: part.id, note: "updated note B")
        try await waitUntil { !reloaded.isMergingClips && reloaded.focusedClip?.parts.last?.clip.note == "updated note B" }
        reloaded.splitFocusedGroup()
        try await waitUntil { !reloaded.isMergingClips && reloaded.clips.count == 3 }
        XCTAssertEqual(reloaded.clips.map(\.note), ["note A", "updated note B", "note C"])
        reloaded.undoLastMerge()
        try await waitUntil { !reloaded.isMergingClips && reloaded.clips.count == 2 }
        XCTAssertEqual(reloaded.focusedClip?.id, ids[0])
        XCTAssertEqual(reloaded.focusedClip?.parts.last?.clip.note, "updated note B")
        reloaded.typeFilter = .text
        XCTAssertFalse(reloaded.canReorderFavorites)
        XCTAssertFalse(reloaded.movePinnedClip(sourceID: ids[0], relativeTo: ids[2], after: true))
    }

    func testDropZonesSeparateReorderingFromMerging() {
        let size = CGSize(width: 220, height: 170)
        XCTAssertEqual(PinnedDropZone.at(CGPoint(x: 0, y: 85), size: size, horizontal: true), .before)
        XCTAssertEqual(PinnedDropZone.at(CGPoint(x: 219, y: 85), size: size, horizontal: true), .after)
        XCTAssertEqual(PinnedDropZone.at(CGPoint(x: 110, y: 85), size: size, horizontal: true), .merge)
        XCTAssertEqual(PinnedDropZone.at(CGPoint(x: 110, y: 0), size: size, horizontal: false), .before)
        XCTAssertEqual(PinnedDropZone.at(CGPoint(x: 110, y: 169), size: size, horizontal: false), .after)
    }

    func testMergeDwellCancelsWhenMovingToReorderEdge() async throws {
        let state = FavoriteDropState()
        state.hover(.merge)
        XCTAssertFalse(state.mergeReady)
        state.hover(.before)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(state.mergeReady)
        XCTAssertEqual(state.zone, .before)
        state.hover(.merge)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(state.mergeReady)
        state.clear()
        XCTAssertNil(state.zone)
        XCTAssertFalse(state.mergeReady)
    }

    func testGroupDisplayCarriesEveryPartNoteAndRenders() async throws {
        let db = Database.makeInMemoryForTests()
        let repo = ClipRepository(database: db)
        for (body, note) in [("发布前检查\n核对版本与签名", "发布前确认没有未保存的内容"),
                             ("回滚步骤\n保留上一版安装包", "旧安装包保留到本轮验证结束")] {
            try repo.insert(DetectedClip(type: .text, app: "test.fixture", title: body.components(separatedBy: "\n")[0],
                                         payload: JSONEncoder().encode(TextPayload(body: body)), searchText: body))
            let record = try XCTUnwrap(repo.recent().first)
            try repo.togglePin(clipId: record.id)
            try repo.updateNote(clipId: record.id, note: note)
        }
        let records = try repo.recent()
        let merged = try repo.mergePinned(sourceID: records[0].id, into: records[1].id)
        let clip = try XCTUnwrap(ClipDisplayItem(record: merged.mergedTarget))
        XCTAssertTrue(clip.isGroup)
        XCTAssertEqual(clip.card.groupCount, 2)
        XCTAssertEqual(clip.parts.map(\.clip.note), ["发布前确认没有未保存的内容", "旧安装包保留到本轮验证结束"])
        let model = ClipsViewModel(repository: repo)
        model.pinnedOnly = true
        let host = NSHostingView(rootView: DetailPane(clip: clip, onPaste: {}, onPastePath: {}, onTogglePin: {},
            onUpdateNote: { _ in }, onNoteEditingChanged: { _ in }, collection: model)
            .background(Color.white).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .white
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "/private/tmp/magpie-favorite-group-native.png"))
        window.setContentSize(NSSize(width: 360, height: 266))
        try await Task.sleep(for: .milliseconds(30))
        host.layoutSubtreeIfNeeded()
        let compact = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: compact)
        try XCTUnwrap(compact.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "/private/tmp/magpie-favorite-group-compact.png"))
    }

    private func waitUntil(_ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for collection update")
    }
}
