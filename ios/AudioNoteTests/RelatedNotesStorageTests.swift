import XCTest
@testable import AudioNote

final class RelatedNotesStorageTests: XCTestCase {

    private var tmpDir: URL!
    private var store: RelatedNotesStorage!
    private let a = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let b = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private let c = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        store = RelatedNotesStorage(fileURL: tmpDir.appendingPathComponent("relatedNotes.json"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testLoadAllReturnsEmptyWhenFileMissing() async throws {
        let all = try await store.loadAll()
        XCTAssertTrue(all.isEmpty)
    }

    func testUpsertThenLoadRoundTrips() async throws {
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        let all = try await store.loadAll()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.score ?? 0, 0.9, accuracy: 0.0001)
    }

    func testUpsertReversedOrderDoesNotDuplicate() async throws {
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        try await store.upsert([NoteRelation(a: b, b: a, score: 0.4)])
        let all = try await store.loadAll()
        XCTAssertEqual(all.count, 1, "same undirected pair must not duplicate")
        XCTAssertEqual(all.first?.score ?? 0, 0.4, accuracy: 0.0001, "later write replaces the score")
    }

    func testRelatedReturnsBothSidesSortedDescending() async throws {
        try await store.upsert([
            NoteRelation(a: a, b: b, score: 0.3),
            NoteRelation(a: a, b: c, score: 0.8),
        ])
        let related = await store.related(to: a)
        XCTAssertEqual(related.map(\.id), [c, b], "descending by score")

        let fromB = await store.related(to: b)
        XCTAssertEqual(fromB.map(\.id), [a], "counterpart, not the queried id")
    }

    func testRelatedOmitsEdgesBelowMinimumScore() async throws {
        try await store.upsert([
            NoteRelation(a: a, b: b, score: 0.29),
            NoteRelation(a: a, b: c, score: RelatedNotesStorage.minimumScore),
        ])
        let related = await store.related(to: a)
        XCTAssertEqual(related.map(\.id), [c], "threshold is inclusive; 0.29 is hidden")
        let all = try await store.loadAll()
        XCTAssertEqual(all.count, 2, "hidden edges are still stored")
    }

    /// `related(to:)` carries the last `try?` in the store (Ruling M), serving
    /// spec §6's "corrupt file → treated as no relations, section hidden" — a
    /// **read/render** policy that must never block the user. This is the only
    /// test that reads through that path: flip the `try?` back to a `try` and
    /// every other test in the suite still passes, because nothing else
    /// exercises it.
    func testRelatedReturnsEmptyOnCorruptFileInsteadOfThrowing() async throws {
        let url = tmpDir.appendingPathComponent("relatedNotes.json")
        try Data("{ this is not json".utf8).write(to: url)
        let related = await store.related(to: a) // non-throwing by contract
        XCTAssertTrue(related.isEmpty, "a corrupt file renders as no relations, never as an error")
        // The read must not have repaired or truncated the file either.
        let after = try Data(contentsOf: url)
        XCTAssertEqual(String(decoding: after, as: UTF8.self), "{ this is not json")
    }

    func testRemoveAllInvolvingDropsOnlyMatchingEdges() async throws {
        try await store.upsert([
            NoteRelation(a: a, b: b, score: 0.9),
            NoteRelation(a: b, b: c, score: 0.5),
        ])
        try await store.removeAll(involving: a)
        let all = try await store.loadAll()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.key, NoteRelation(a: b, b: c, score: 0).key)
    }

    func testLoadAllOnCorruptFileThrowsAndLeavesFileIntact() async throws {
        let url = tmpDir.appendingPathComponent("relatedNotes.json")
        try Data("{ this is not json".utf8).write(to: url)
        do {
            _ = try await store.loadAll()
            XCTFail("expected a decode failure")
        } catch {
            // Expected. The caller (RelatedNotesService / detail view) swallows
            // this; the point is that it throws rather than crashing.
        }
        // The malformed file must survive the failed read, not be truncated.
        let after = try Data(contentsOf: url)
        XCTAssertEqual(String(decoding: after, as: UTF8.self), "{ this is not json")
    }

    func testUpsertOnCorruptFileThrowsAndLeavesFileIntact() async throws {
        let url = tmpDir.appendingPathComponent("relatedNotes.json")
        try Data("{ this is not json".utf8).write(to: url)
        do {
            try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
            XCTFail("expected upsert to propagate the decode failure")
        } catch {
            // Expected. The swallow belongs in the caller (`link(for:)`), not
            // here — a store that merged into an empty set would silently
            // overwrite relations that are never recomputed.
        }
        // No write may have happened: the file is still byte-for-byte intact.
        let after = try Data(contentsOf: url)
        XCTAssertEqual(String(decoding: after, as: UTF8.self), "{ this is not json")
    }

    // MARK: - P2-3: the `.bak` sibling of `relatedNotes.json`
    //
    // Spec §7 (P2-3): a relation is measured exactly once (§4.4) and is
    // never recomputed, so losing the file loses it permanently. Every
    // successful write therefore mirrors the same edges to
    // `relatedNotes.json.bak`, and a read serves the backup when the main
    // file is missing or undecodable. The read never repairs the main
    // file — the damaged bytes stay for the user to inspect — and the
    // next successful write rewrites a clean main from the backup.

    private var mainURL: URL { tmpDir.appendingPathComponent("relatedNotes.json") }
    private var backupURL: URL { tmpDir.appendingPathComponent("relatedNotes.json.bak") }

    func testWriteMirrorsTheEdgesToTheBackupFile() async throws {
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        let data = try Data(contentsOf: backupURL)
        let edges = try JSONDecoder().decode([NoteRelation].self, from: data)
        XCTAssertEqual(edges.map(\.key), [NoteRelation(a: a, b: b, score: 0).key])
    }

    func testLoadServesTheBackupWhenTheMainFileIsMissing() async throws {
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        try FileManager.default.removeItem(at: mainURL)
        let all = try await store.loadAll()
        XCTAssertEqual(all.map(\.key), [NoteRelation(a: a, b: b, score: 0).key])
    }

    func testLoadServesTheBackupWhenTheMainFileIsCorrupt() async throws {
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        try Data("{ this is not json".utf8).write(to: mainURL)
        let all = try await store.loadAll()
        XCTAssertEqual(all.map(\.key), [NoteRelation(a: a, b: b, score: 0).key])
        // The read must not repair: the damaged bytes stay for the user.
        let after = try String(contentsOf: mainURL, encoding: .utf8)
        XCTAssertEqual(after, "{ this is not json")
    }

    func testRelatedServesTheBackupWhenTheMainFileIsCorrupt() async throws {
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        try Data("{ this is not json".utf8).write(to: mainURL)
        let related = await store.related(to: a) // non-throwing by contract
        XCTAssertEqual(related.map(\.id), [b], "the section comes back from the backup")
    }

    func testLoadStillThrowsWhenNeitherFileDecodes() async throws {
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        try Data("{ nope".utf8).write(to: mainURL)
        try Data("{ also nope".utf8).write(to: backupURL)
        do {
            _ = try await store.loadAll()
            XCTFail("expected the decode failure to surface when the backup cannot save the read")
        } catch {
            // Expected.
        }
    }

    func testUpsertHealsTheMainFileFromTheBackup() async throws {
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        try await store.upsert([NoteRelation(a: b, b: c, score: 0.5)])
        try Data("{ this is not json".utf8).write(to: mainURL)
        // The main file is gone as far as the store is concerned; the
        // mirror follows every write, so it still holds both edges. The
        // next write must read through the mirror, merge, and rewrite a
        // clean main.
        try await store.upsert([NoteRelation(a: c, b: a, score: 0.4)])
        let all = try await store.loadAll()
        XCTAssertEqual(Set(all.map(\.key)), Set([
            NoteRelation(a: a, b: b, score: 0).key,
            NoteRelation(a: b, b: c, score: 0).key,
            NoteRelation(a: a, b: c, score: 0).key,
        ]))
        // The damaged bytes were replaced by a file that decodes.
        _ = try JSONDecoder().decode([NoteRelation].self, from: Data(contentsOf: mainURL))
    }

    func testABackupWriteFailureDoesNotFailThePrimaryWrite() async throws {
        // A directory sitting at the backup path makes the mirror write
        // fail; the primary write must still succeed and still decode.
        try FileManager.default.createDirectory(at: backupURL, withIntermediateDirectories: true)
        try await store.upsert([NoteRelation(a: a, b: b, score: 0.9)])
        let all = try await store.loadAll()
        XCTAssertEqual(all.count, 1)
    }

    func testUpsertWithDuplicatePairsInExistingFileDoesNotTrap() async throws {
        let url = tmpDir.appendingPathComponent("relatedNotes.json")
        // Raw JSON, not encoded NoteRelations: the normalizing `init` would
        // order both rows identically, so encoding could never produce the
        // duplicate key. §4.3 makes {a,b} and {b,a} one edge, so a hand-edited
        // file can legitimately hold both spellings.
        let aString = a.uuidString
        let bString = b.uuidString
        let json = """
        [
          {"a": "\(aString)", "b": "\(bString)", "score": 0.2},
          {"a": "\(bString)", "b": "\(aString)", "score": 0.5}
        ]
        """
        try Data(json.utf8).write(to: url)

        // Must not trap on the duplicate key.
        try await store.upsert([NoteRelation(a: a, b: c, score: 0.7)])

        // The duplicate pair collapses to one edge; the new pair is added.
        let all = try await store.loadAll()
        XCTAssertEqual(all.count, 2, "duplicate pair must collapse, new pair added")
        XCTAssertTrue(all.contains { $0.key == NoteRelation(a: a, b: c, score: 0).key })
        XCTAssertTrue(all.contains { $0.key == NoteRelation(a: a, b: b, score: 0).key })
    }
}
