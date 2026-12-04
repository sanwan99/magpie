import XCTest
import GRDB
@testable import Magpie

final class ClipRepositorySearchTests: XCTestCase {

    private var db: Magpie.Database!
    private var repo: ClipRepository!

    override func setUp() async throws {
        db = Magpie.Database.makeInMemoryForTests()
        repo = ClipRepository(database: db)
    }

    override func tearDown() async throws {
        repo = nil
        db = nil
    }

    func testSearchRevisionTracksQueryLimitAndEditsWithTheSameRowCount() throws {
        try insertText(body: "first", app: nil)
        try insertText(body: "second", app: nil)
        let page = try XCTUnwrap(repo.searchIfChanged(.empty, limit: 1, since: nil))
        let displayed = try XCTUnwrap(page.records.first)
        XCTAssertEqual(page.totalCount, 2)
        XCTAssertNil(try repo.searchIfChanged(.empty, limit: 1, since: page.revision))

        let expanded = try XCTUnwrap(repo.searchIfChanged(.empty, limit: 2, since: page.revision))
        XCTAssertEqual(expanded.records.count, 2)
        let pinned = SearchQueryParser.parse("", pinnedOnly: true)
        let filtered = try XCTUnwrap(repo.searchIfChanged(pinned, limit: 1, since: page.revision))
        XCTAssertTrue(filtered.records.isEmpty)
        XCTAssertEqual(filtered.totalCount, 2)
        XCTAssertNil(try repo.searchIfChanged(pinned, limit: 1, since: filtered.revision))

        try repo.updateNote(clipId: displayed.id, note: "edited")
        let edited = try XCTUnwrap(repo.searchIfChanged(.empty, limit: 1, since: page.revision))
        XCTAssertEqual(edited.records.first?.note, "edited")
        XCTAssertEqual(edited.totalCount, 2)
    }

    func testSearchRevisionDistinguishesUnicodeSpellingsInNotes() throws {
        let clip = try insertPinned(body: "meeting", note: "café")
        let composed = SearchQueryParser.parse("café")
        let decomposed = SearchQueryParser.parse("cafe\u{301}")
        let page = try XCTUnwrap(repo.searchIfChanged(composed, limit: 1, since: nil))
        XCTAssertEqual(page.records.map(\.id), [clip.id])
        XCTAssertTrue(try repo.search(decomposed).isEmpty)

        let changed = try XCTUnwrap(repo.searchIfChanged(decomposed, limit: 1, since: page.revision))
        XCTAssertTrue(changed.records.isEmpty)
    }

    func testSearchRevisionDetectsEditsFromAnotherConnection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clips.sqlite")
        let reader = ClipRepository(database: try .openForTests(at: url))
        let writer = ClipRepository(database: try .openForTests(at: url))
        try reader.insert(XCTUnwrap(ClipDetector.detectFromString("shared history", app: nil)))
        let page = try XCTUnwrap(reader.searchIfChanged(.empty, limit: 2, since: nil))
        let clip = try XCTUnwrap(page.records.first)

        try writer.updateNote(clipId: clip.id, note: "external edit")
        let edited = try XCTUnwrap(reader.searchIfChanged(.empty, limit: 2, since: page.revision))
        XCTAssertEqual(edited.records.first?.note, "external edit")
        XCTAssertNil(try reader.searchIfChanged(.empty, limit: 2, since: edited.revision))
    }

    func testAppFacetMatchesBundleIdentifierSubstring() throws {
        try insertText(body: "hook implementation", app: "com.microsoft.VSCode")
        try insertText(body: "shell notes", app: "com.apple.Terminal")

        let result = try repo.search(SearchQueryParser.parse("app:vscode"))

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.app, "com.microsoft.VSCode")
    }

    func testFreeTextTermDoesNotMatchSourceApp() throws {
        try insertText(body: "shared clipboard body", app: "com.microsoft.VSCode")
        try insertText(body: "shared clipboard body", app: "com.apple.Terminal")

        let result = try repo.search(SearchQueryParser.parse("vscode"))

        XCTAssertTrue(result.isEmpty)
    }

    func testAppFacetCombinesWithFreeTextBodyTerms() throws {
        try insertText(body: "react hook example", app: "com.microsoft.VSCode")
        try insertText(body: "react hook example", app: "com.apple.Terminal")
        try insertText(body: "react state example", app: "com.microsoft.VSCode")

        let result = try repo.search(SearchQueryParser.parse("app:vscode hook"))

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.app, "com.microsoft.VSCode")
        XCTAssertEqual(result.first?.title, "react hook example")
    }

    func testAppFacetAllowsSearchingCodexSourceExplicitly() throws {
        try insertText(body: "plain unrelated text", app: "com.openai.chat")
        try insertText(body: "plain unrelated text", app: "ai.codex.desktop")

        let result = try repo.search(SearchQueryParser.parse("app:codex"))

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.app, "ai.codex.desktop")
    }

    func testCJKTermsUseSubstringFallbackAndKeepAndSemantics() throws {
        try insertText(
            body: "请以资深 Java/Spring/MyBatis 代码审查视角，review 仓库：/Users/example/iam",
            app: "ai.codex.desktop"
        )
        try insertText(
            body: "review 仓库，但没有另一个中文关键词",
            app: "ai.codex.desktop"
        )

        let result = try repo.search(SearchQueryParser.parse("review 仓库 资深"))

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.title, "请以资深 Java/Spring/MyBatis 代码审查视角，review 仓库：/Users/example/iam")
    }

    func testQuotedPhraseSearchUsesSinglePhraseTerm() throws {
        try insertText(body: "say hello world today", app: "com.microsoft.VSCode")
        try insertText(body: "hello there world", app: "com.apple.Terminal")

        let result = try repo.search(SearchQueryParser.parse("\"hello world\""))

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.title, "say hello world today")
    }

    func testNewClipsStartWithEmptyNote() throws {
        try insertText(body: "plain clip", app: "abnerworks.Typora")

        let clip = try XCTUnwrap(repo.recent(limit: 1).first)

        XCTAssertEqual(clip.note, "")
    }

    func testUpdateNoteTrimsAndPersistsPinnedClipNote() throws {
        try insertText(body: "pinned api token example", app: "abnerworks.Typora")
        let clip = try XCTUnwrap(repo.recent(limit: 1).first)

        try repo.togglePin(clipId: clip.id)
        try repo.updateNote(clipId: clip.id, note: "  release checklist  ")

        let updated = try XCTUnwrap(repo.recent(limit: 1).first)
        XCTAssertTrue(updated.pinned)
        XCTAssertEqual(updated.note, "release checklist")

        try repo.updateNote(clipId: clip.id, note: "")
        let cleared = try XCTUnwrap(repo.recent(limit: 1).first)
        XCTAssertEqual(cleared.note, "")
    }

    func testFreeTextSearchMatchesClipNote() throws {
        try insertText(body: "ordinary clipboard body", app: "abnerworks.Typora")
        let clip = try XCTUnwrap(repo.recent(limit: 1).first)
        try repo.togglePin(clipId: clip.id)
        try repo.updateNote(clipId: clip.id, note: "客户回访话术")

        let result = try repo.search(SearchQueryParser.parse("回访"))

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.note, "客户回访话术")
    }

    func testPinnedMergePreservesBodyOrderMetadataAndHistory() throws {
        let target = try insertPinned(body: "  target\n", note: "target note")
        let source = try insertPinned(body: "\nsource  ", note: "source note")

        let merge = try repo.mergePinned(sourceID: source.id, into: target.id)

        XCTAssertEqual(merge.originalTarget, target)
        XCTAssertEqual(merge.originalSource, source)
        XCTAssertEqual(merge.targetID, target.id)
        var expectedTarget = target
        expectedTarget.payload = try JSONEncoder().encode(TextPayload(body: "  target\n\n\n---\n\n\nsource  "))
        expectedTarget.note = "target note\n\n---\n\nsource note"
        expectedTarget.groupParts = merge.mergedTarget.groupParts
        expectedTarget.favoriteOrder = merge.mergedTarget.favoriteOrder
        let members = try JSONDecoder().decode([ClipGroupPart].self, from: XCTUnwrap(merge.mergedTarget.groupParts))
        XCTAssertEqual(members.map(\.original.note), ["target note", "source note"])
        var expectedSource = source
        expectedSource.pinned = false
        XCTAssertEqual(merge.mergedTarget, expectedTarget)
        XCTAssertEqual(try record(target.id), expectedTarget)
        XCTAssertEqual(try record(source.id), expectedSource)
        XCTAssertEqual(try repo.count(), 2)
    }

    func testPinnedMergeSupportsCodeAndMixedTypesKeepingTargetLanguage() throws {
        let pairs: [(ClipType, ClipType)] = [(.code, .code), (.code, .text), (.text, .code)]
        for (targetType, sourceType) in pairs {
            let target = try insertPinned(body: "target", type: targetType, lang: "swift")
            let source = try insertPinned(body: "source", type: sourceType, lang: "python")

            let merge = try repo.mergePinned(sourceID: source.id, into: target.id)

            XCTAssertEqual(merge.mergedTarget.type, targetType.rawValue)
            if targetType == .code {
                let payload = try JSONDecoder().decode(CodePayload.self, from: merge.mergedTarget.payload)
                XCTAssertEqual(payload.body, "target\n\n---\n\nsource")
                XCTAssertEqual(payload.lang, "swift")
            } else {
                let payload = try JSONDecoder().decode(TextPayload.self, from: merge.mergedTarget.payload)
                XCTAssertEqual(payload.body, "target\n\n---\n\nsource")
            }
        }
    }

    func testPinnedMergeUpdatesFTSAndUndoRestoresBothRowsAndFTS() throws {
        let target = try insertPinned(body: "targettoken", type: .code, lang: "swift")
        let source = try insertPinned(body: "sourcetoken")
        let merge = try repo.mergePinned(sourceID: source.id, into: target.id)
        XCTAssertEqual(
            Set(try repo.search(SearchQueryParser.parse("sourcetoken")).map(\.id)),
            Set([target.id, source.id])
        )

        try repo.undoPinnedMerge(merge)

        var restoredTarget = try record(target.id)
        var restoredSource = try record(source.id)
        restoredTarget.favoriteOrder = target.favoriteOrder
        restoredSource.favoriteOrder = source.favoriteOrder
        XCTAssertEqual(restoredTarget, target)
        XCTAssertEqual(restoredSource, source)
        XCTAssertEqual(try repo.search(SearchQueryParser.parse("sourcetoken")).map(\.id), [source.id])
        XCTAssertEqual(try repo.search(SearchQueryParser.parse("targettoken")).map(\.id), [target.id])
        XCTAssertEqual(try repo.count(), 2)
    }

    func testPinnedMergeRejectsSameAndMissingIDsWithoutWrites() throws {
        let target = try insertPinned(body: "target")
        let source = try insertPinned(body: "source")
        try assertMergeFails(sourceID: target.id, targetID: target.id, error: .sameClip)
        try assertMergeFails(sourceID: "missing", targetID: target.id, error: .missingClip)
        try assertMergeFails(sourceID: source.id, targetID: "missing", error: .missingClip)
    }

    func testPinnedMergeRejectsUnpinnedUnsupportedAndCorruptRowsWithoutWrites() throws {
        for changeSource in [false, true] {
            for scenario in 0..<4 {
                let target = try insertPinned(body: "target")
                let source = try insertPinned(body: "source")
                let id = changeSource ? source.id : target.id
                let expected: PinnedClipMergeError
                switch scenario {
                case 0:
                    try repo.togglePin(clipId: id)
                    expected = .notPinned
                case 1:
                    try db.dbQueue.write { db in
                        try db.execute(sql: "UPDATE clips SET type = 'url' WHERE id = ?", arguments: [id])
                    }
                    expected = .unsupportedType
                case 2:
                    try db.dbQueue.write { db in
                        try db.execute(sql: "UPDATE clips SET payload = ? WHERE id = ?", arguments: [Data("broken".utf8), id])
                    }
                    expected = .invalidPayload
                default:
                    try db.dbQueue.write { db in
                        try db.execute(sql: "UPDATE clips SET type = 'code', payload = ? WHERE id = ?", arguments: [Data("{}".utf8), id])
                    }
                    expected = .invalidPayload
                }
                try assertMergeFails(sourceID: source.id, targetID: target.id, error: expected)
            }
        }
    }

    func testRepeatedPinnedMergeDoesNotAppendAgain() throws {
        let target = try insertPinned(body: "target")
        let source = try insertPinned(body: "source")
        let merge = try repo.mergePinned(sourceID: source.id, into: target.id)

        try assertMergeFails(sourceID: source.id, targetID: target.id, error: .notPinned)

        XCTAssertEqual(try record(target.id), merge.mergedTarget)
        XCTAssertEqual(try repo.count(), 2)
    }

    func testPinnedMergeRollsBackTargetWhenSourceWriteFails() throws {
        let target = try insertPinned(body: "targettoken")
        let source = try insertPinned(body: "sourcetoken")
        try db.dbQueue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_unpin BEFORE UPDATE OF pinned ON clips
                WHEN NEW.pinned = 0 BEGIN SELECT RAISE(ABORT, 'test failure'); END
                """)
        }

        try assertMergeFails(sourceID: source.id, targetID: target.id, error: .storageFailure)

        XCTAssertEqual(try repo.search(SearchQueryParser.parse("sourcetoken")).map(\.id), [source.id])
    }

    func testUndoPinnedMergeRejectsLaterChangesToEitherRow() throws {
        for changeSource in [false, true] {
            let target = try insertPinned(body: "target")
            let source = try insertPinned(body: "source")
            let merge = try repo.mergePinned(sourceID: source.id, into: target.id)
            if changeSource {
                try repo.updateNote(clipId: source.id, note: "new user note")
            } else {
                let parts = try JSONDecoder().decode([ClipGroupPart].self, from: XCTUnwrap(merge.mergedTarget.groupParts))
                _ = try repo.updatePinnedPartNote(groupID: target.id, partID: parts[0].id, note: "new user note")
            }
            let before = try allRecords()

            XCTAssertThrowsError(try repo.undoPinnedMerge(merge)) { error in
                XCTAssertEqual(error as? PinnedClipMergeError, .changedSinceMerge)
            }

            XCTAssertEqual(try allRecords(), before)
        }
    }

    func testUndoPinnedMergeRejectsMissingRowAndRepeatedUndo() throws {
        let target = try insertPinned(body: "target")
        let source = try insertPinned(body: "source")
        let merge = try repo.mergePinned(sourceID: source.id, into: target.id)
        try repo.undoPinnedMerge(merge)
        XCTAssertThrowsError(try repo.undoPinnedMerge(merge)) { error in
            XCTAssertEqual(error as? PinnedClipMergeError, .changedSinceMerge)
        }
        let secondMerge = try repo.mergePinned(sourceID: source.id, into: target.id)
        try db.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM clips WHERE id = ?", arguments: [source.id])
        }
        let before = try allRecords()
        XCTAssertThrowsError(try repo.undoPinnedMerge(secondMerge)) { error in
            XCTAssertEqual(error as? PinnedClipMergeError, .changedSinceMerge)
        }
        XCTAssertEqual(try allRecords(), before)
    }

    private func insertPinned(
        body: String,
        type: ClipType = .text,
        lang: String? = nil,
        note: String = "kept note"
    ) throws -> ClipRecord {
        let payload = type == .code
            ? try JSONEncoder().encode(CodePayload(body: body, lang: lang))
            : try JSONEncoder().encode(TextPayload(body: body))
        let clip = ClipRecord(
            id: UUID().uuidString, type: type.rawValue, app: "test.source",
            createdAt: 12345, pinned: true, tags: "[\"kept-tag\"]", note: note,
            title: "kept title", payload: payload
        )
        try db.dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO clips (id, type, app, created_at, pinned, tags, note, title, payload)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [clip.id, clip.type, clip.app, clip.createdAt, clip.pinned, clip.tags, clip.note, clip.title, clip.payload])
            try db.execute(sql: "INSERT INTO clips_fts (clip_id, title, body, tags) VALUES (?, ?, ?, ?)", arguments: [clip.id, clip.title, body, "kept-tag"])
        }
        return clip
    }

    private func record(_ id: String) throws -> ClipRecord {
        try XCTUnwrap(repo.recent(limit: 1000).first { $0.id == id })
    }

    private func allRecords() throws -> [ClipRecord] {
        try repo.recent(limit: 1000).sorted { $0.id < $1.id }
    }

    private func assertMergeFails(sourceID: String, targetID: String, error expected: PinnedClipMergeError) throws {
        let before = try allRecords()
        XCTAssertThrowsError(try repo.mergePinned(sourceID: sourceID, into: targetID)) { error in
            XCTAssertEqual(error as? PinnedClipMergeError, expected)
        }
        XCTAssertEqual(try allRecords(), before)
    }

    private func insertText(body: String, app: String?) throws {
        let payload = try JSONEncoder().encode(TextPayload(body: body))
        let detected = DetectedClip(
            type: .text,
            app: app,
            title: body,
            payload: payload,
            searchText: body
        )
        try repo.insert(detected)
    }
}

final class RepositoryPerformanceTests: XCTestCase {
    func testLargeHistoriesRemainBoundedAndSearchable() throws {
        // Synthetic fixtures only. Times include GRDB/decoding for repository
        // operations; they are diagnostic measurements, not timing assertions.
        for count in [1_000, 10_000, 50_000] {
            let db = Magpie.Database.makeInMemoryForTests()
            try db.dbQueue.write { connection in
                for i in 0..<count {
                    let body = "entry \(i) " + (i % 97 == 0 ? "needle 客户回访记录" : "ordinary 常规记录")
                    let payload = try JSONEncoder().encode(TextPayload(body: body))
                    try connection.execute(sql: "INSERT INTO clips(id,type,app,created_at,title,payload,payload_hash) VALUES(?,'text','com.example.Editor',?,?,?,?)",
                        arguments: ["\(i)", Double(i), body, payload, ClipRepository.payloadHash(payload)])
                    try connection.execute(sql: "INSERT INTO clips_fts(clip_id,title,body,tags) VALUES(?,?,?,'')",
                        arguments: ["\(i)", body, body])
                    try connection.execute(sql: "UPDATE clips SET fts_rowid=? WHERE id=?", arguments: [connection.lastInsertedRowID, "\(i)"])
                }
            }
            let repository = ClipRepository(database: db)
            for query in ["", "needle", "回访"] {
                let started = ProcessInfo.processInfo.systemUptime
                let rows = try repository.search(SearchQueryParser.parse(query))
                let ms = (ProcessInfo.processInfo.systemUptime - started) * 1000
                XCTAssertLessThanOrEqual(rows.count, 200)
                XCTAssertFalse(rows.isEmpty)
                print("BENCH history=\(count) queryKind=\(query.isEmpty ? "recent" : query == "needle" ? "ascii" : "cjk") elapsedMS=\(ms)")
            }
            XCTAssertEqual(try repository.count(), count)
        }
    }

    func testHashDedupPreservesPinNoteAndAppIdentity() throws {
        let db = Magpie.Database.makeInMemoryForTests(), body = "duplicate payload"
        let repository = ClipRepository(database: db)
        let clip = try XCTUnwrap(ClipDetector.detectFromString(body, app: "app.one"))
        try repository.insert(clip)
        let id = try XCTUnwrap(repository.recent().first?.id)
        try repository.togglePin(clipId: id)
        try repository.updateNote(clipId: id, note: "preserved")
        try repository.insert(clip)
        XCTAssertEqual(try repository.count(), 1)
        let record = try XCTUnwrap(repository.recent().first)
        XCTAssertTrue(record.pinned); XCTAssertEqual(record.note, "preserved")
        try repository.insert(XCTUnwrap(ClipDetector.detectFromString(body, app: "app.two")))
        XCTAssertEqual(try repository.count(), 2)
        XCTAssertEqual(try repository.search(SearchQueryParser.parse("duplicate")).count, 2)
        XCTAssertTrue(try repository.search(SearchQueryParser.parse("duplicate"), limit: -1).isEmpty)
    }
}
