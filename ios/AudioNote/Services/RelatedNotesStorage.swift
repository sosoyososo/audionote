import Foundation

/// Persists "these two notes are related" edges to `relatedNotes.json`,
/// a sibling of `transcriptions.json` in the user's AudioNote folder.
///
/// Deliberately does **not** cache: the file is a few KB and re-reading it
/// per detail view is cheaper than the invalidation a cache would need.
///
/// Every successful write also mirrors the same bytes to
/// `relatedNotes.json.bak` next to it (spec §7 P2-3). A relation is
/// measured exactly once (§4.4) and never recomputed, so a lost file is
/// lost forever — the mirror is the only recovery. Reads serve the mirror
/// when the main file is missing or undecodable; they never repair the
/// main file, and the next successful write rewrites a clean one.
///
/// Singleton reads through `StorageCoordinator`; the `fileURL` initializer
/// exists so unit tests can point it at a temp directory.
final class RelatedNotesStorage {

    /// Edges scoring below this are stored but never displayed. Sitting well
    /// inside the LLM's plausible output range keeps visibility from flipping
    /// on a knife-edge comparison.
    static let minimumScore: Double = 0.3

    static let shared = RelatedNotesStorage()

    private let fileURL: URL?

    private init() {
        fileURL = nil // resolved lazily per call via StorageCoordinator
    }

    /// Test seam. When set, all reads and writes go to this exact URL.
    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    // MARK: - URL resolution

    private func resolvedURL() async -> URL? {
        if let fileURL { return fileURL }
        return await MainActor.run {
            StorageCoordinator.shared.isReady
                ? StorageCoordinator.shared.relatedNotesURL
                : nil
        }
    }

    /// The mirror's URL: the main file's name with `.bak` appended, in the
    /// same folder. Derived from whatever URL the main file resolved to so
    /// the test seam gets its own mirror for free.
    private func resolvedBackupURL() async -> URL? {
        guard let url = await resolvedURL() else { return nil }
        return url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".bak")
    }

    // MARK: - Reads

    func loadAll() async throws -> [NoteRelation] {
        guard let url = await resolvedURL() else { return [] }

        // The main file is missing. That is the normal "nothing yet" state,
        // but the mirror may still hold edges the main file once held —
        // external deletions (a sync conflict, a manual cleanup) take the
        // main file first. Fall back to the mirror; still `[]` when there
        // is none.
        guard FileManager.default.fileExists(atPath: url.path) else {
            return await backupEdges() ?? []
        }

        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([NoteRelation].self, from: data)
        } catch {
            // The main file is there but undecodable. Try the mirror before
            // giving up; when neither reads, rethrow the main file's own
            // error so the caller still sees a read failure instead of a
            // silently empty merge set. The damaged bytes are left in place:
            // reads never repair, `upsert`/`removeAll` rewrite a clean main
            // from the mirror on their next pass.
            if let edges = await backupEdges() { return edges }
            throw error
        }
    }

    /// The edges in the `.bak` mirror, or `nil` when it is absent or does
    /// not decode either. A mirror is a *second chance*, not a third
    /// failure mode: its own unreadability degrades the read to the main
    /// file's fate, it never invents one.
    private func backupEdges() async -> [NoteRelation]? {
        guard let url = await resolvedBackupURL(),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([NoteRelation].self, from: data)
        } catch {
            Logger.warning("relatedNotes backup undecodable: \(error.localizedDescription)")
            return nil
        }
    }

    /// Counterpart notes for `id`, strongest first, threshold applied.
    ///
    /// Ties on score break by `uuidString`. Without that the order of two
    /// equally-scored neighbours would follow whatever order the file happens
    /// to hold — and `upsert` writes `Array(merged.values)`, which is
    /// Dictionary hash order, seeded per process. The list would then reshuffle
    /// between launches, which §4.3/§4.4 forbid. `upsert` dedupes by `key`, so
    /// the ids reaching the sort are distinct and `(score, uuidString)` is a
    /// total order — stable in a way Swift's sort alone does not guarantee.
    func related(to id: UUID) async -> [RelatedNote] {
        guard let all = try? await loadAll() else { return [] }
        return all
            .compactMap { edge -> RelatedNote? in
                guard let other = edge.otherID(from: id),
                      edge.score >= Self.minimumScore else { return nil }
                return RelatedNote(id: other, score: edge.score)
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    // MARK: - Writes

    /// Merge `relations` into the stored set. An existing undirected pair has
    /// its score replaced rather than duplicated.
    ///
    /// A read failure propagates rather than defaulting to an empty merge set:
    /// overwriting an undecodable file would destroy relations that, per §4.4,
    /// are never recomputed. Callers (`link(for:)`, the delete path) swallow.
    func upsert(_ relations: [NoteRelation]) async throws {
        guard !relations.isEmpty else { return }
        // `uniquingKeysWith:` rather than `Dictionary(uniqueKeysWithValues:)`:
        // a hand-edited or partially-merged file can hold a duplicate pair,
        // and that must degrade, never trap.
        let existing = try await loadAll()
        var merged = Dictionary(existing.map { ($0.key, $0) },
                                uniquingKeysWith: { first, _ in first })
        for relation in relations {
            merged[relation.key] = relation
        }
        try await saveAll(Array(merged.values))
    }

    /// Drop every edge touching `id`. Called when a note is **deleted**.
    ///
    /// Archive deliberately does not call this — an archived note keeps its
    /// edges and is filtered at render time, so unarchiving restores its
    /// relations for free. Cleaning up here would destroy relations that,
    /// per §4.4, are never recomputed.
    func removeAll(involving id: UUID) async throws {
        let all = try await loadAll()
        let kept = all.filter { !$0.involves(id) }
        guard kept.count != all.count else { return }
        try await saveAll(kept)
    }

    private func saveAll(_ relations: [NoteRelation]) async throws {
        guard let url = await resolvedURL() else {
            throw StorageError.writeFailed(
                NSError(domain: "RelatedNotesStorage", code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Storage not bootstrapped"])
            )
        }
        let data = try JSONEncoder().encode(relations)
        try data.write(to: url, options: .atomic)

        // Mirror the same bytes to the `.bak` sibling — best effort. This is
        // the write-time half of P2-3: the mirror exists to survive the main
        // file's *loss*, so it is written after the main file succeeds and
        // must never turn a good write into a failed one. A failing mirror
        // only costs recoverability, and the next successful write retries it.
        if let backupURL = await resolvedBackupURL() {
            do {
                try data.write(to: backupURL, options: .atomic)
            } catch {
                Logger.warning(
                    "relatedNotes backup write failed: \(error.localizedDescription)"
                )
            }
        }
    }
}
