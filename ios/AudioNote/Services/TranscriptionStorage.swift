import Foundation

enum StorageError: LocalizedError {
    case fileNotFound
    case encodingFailed
    case decodingFailed
    case writeFailed(Error)
    case deleteFailed(Error)
    /// The data folder could not be reached, so the library is unknown —
    /// **not** empty. ADR-0007: a library that could not be read must never
    /// be treated as an empty one, by a writer either.
    case libraryUnreachable

    var errorDescription: String? {
        switch self {
        case .fileNotFound:
            return "文件不存在"
        case .encodingFailed:
            return "编码失败"
        case .decodingFailed:
            return "解码失败"
        case .writeFailed(let error):
            return "写入失败: \(error.localizedDescription)"
        case .deleteFailed(let error):
            return "删除失败: \(error.localizedDescription)"
        case .libraryUnreachable:
            return "数据文件夹当前不可访问"
        }
    }
}

actor TranscriptionStorage {
    static let shared = TranscriptionStorage()

    /// The outcome of reading the records file.
    ///
    /// The distinction that matters: a library that has never been written
    /// (`noFile`) is a normal empty state, while a file that exists but
    /// cannot be parsed (`corrupted`) is a failure the user has to be told
    /// about. Collapsing them into "no records" is how a corrupted
    /// library starts looking like a deleted one.
    enum LoadOutcome {
        /// `transcriptions.json` does not exist — and no audio is sitting
        /// in the folder either. Nothing has been saved yet.
        case noFile
        /// `transcriptions.json` does not exist, but `count` audio files
        /// are still in `Recordings/`.
        ///
        /// The library was removed from outside the app — or the app was
        /// pointed at a folder whose records file was never written. The
        /// recordings themselves are still there. Rendering this as an
        /// empty library would tell the user "you haven't recorded
        /// anything" while their audio sits in the folder, which is the
        /// one thing they most need to be told is not the case.
        case noFileButAudioRemains(count: Int)
        /// The file exists and parsed.
        case records([TranscriptionRecord])
        /// The file exists but could not be read or decoded.
        case corrupted(Error)
    }

    /// Test seam. When set, every read and write goes to this exact file
    /// URL instead of the user-picked folder. Mirrors the seam
    /// `RelatedNotesStorage` already has, for the same reason: the
    /// storage layer is where data is won and lost, so it is the layer
    /// that most needs to be testable.
    private let fileURLOverride: URL?

    /// Test seam for the recordings directory — see `fileURLOverride`.
    private let recordingsDirectoryOverride: URL?

    /// Resolve the JSON URL via the main-actor `StorageCoordinator`. Hop to
    /// main, then return the cached URL. Returns `nil` when storage has not
    /// been bootstrapped yet (first launch, before the user picks a folder
    /// via OnboardingView). Callers treat `nil` as "no records".
    private func jsonURLOrNil() async -> URL? {
        if let fileURLOverride { return fileURLOverride }
        return await MainActor.run {
            StorageCoordinator.shared.isReady
                ? StorageCoordinator.shared.jsonURL
                : nil
        }
    }

    private init() {
        fileURLOverride = nil
        recordingsDirectoryOverride = nil
    }

    /// Test seam — see `fileURLOverride`.
    init(fileURL: URL, recordingsDirectory: URL? = nil) {
        fileURLOverride = fileURL
        recordingsDirectoryOverride = recordingsDirectory
    }

    /// Read the records file, distinguishing "not there yet" from "there
    /// but broken".
    ///
    /// `loadAll()` (below) collapses both into an empty array or a thrown
    /// error. The view model needs the distinction, because a corrupted
    /// file rendered as an empty list is indistinguishable from a library
    /// the user never filled — and the user's reaction to the second is
    /// "where did my data go?", which is exactly the wrong conclusion.
    func loadOutcome() async -> LoadOutcome {
        guard let url = await jsonURLOrNil() else { return .noFile }

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            // The records file is gone. Before calling this "empty",
            // look for the audio it used to point at — the two facts
            // call for completely different things to say to the user.
            let orphans = await orphanedAudioCount()
            return orphans > 0 ? .noFileButAudioRemains(count: orphans) : .noFile
        }

        do {
            let data = try Data(contentsOf: url)
            let records = try JSONDecoder().decode([TranscriptionRecord].self, from: data)
            return .records(records.sorted { $0.createdAt > $1.createdAt })
        } catch {
            return .corrupted(error)
        }
    }

    /// How many `.m4a` files are sitting in `Recordings/` with no record
    /// pointing at them.
    ///
    /// Zero when the directory is missing (nothing was ever recorded) or
    /// when the app has no access to it. Deliberately cheap: it runs only
    /// on the path where the records file is *absent*, which is the rare
    /// case.
    private func orphanedAudioCount() async -> Int {
        guard let directory = await recordingsDirectoryOrNil() else { return 0 }
        guard let names = try? FileManager.default.contentsOfDirectory(
            atPath: directory.path
        ) else { return 0 }
        return names.filter { $0.hasSuffix(".m4a") }.count
    }

    /// The `Recordings/` directory, honouring the test seam. `nil` before
    /// storage has been bootstrapped (first launch, no folder picked yet).
    private func recordingsDirectoryOrNil() async -> URL? {
        if let recordingsDirectoryOverride { return recordingsDirectoryOverride }
        return await MainActor.run { () -> URL? in
            StorageCoordinator.shared.isReady
                ? StorageCoordinator.shared.recordingsDirectoryURL
                : nil
        }
    }

    /// Whether the record's audio file is gone from `Recordings/` — the
    /// state spec §7 P2-2 asks the detail view to render instead of a dead
    /// player bar.
    ///
    /// Derived on every read, **never persisted**: an externally deleted
    /// file (a manual cleanup, a sync conflict) can also come back, and a
    /// stored tombstone would need its own recovery path. A record with no
    /// audio reference has nothing to miss and reports `false`; so does an
    /// unbootstrapped storage, where the directory is simply unknown.
    func audioFileMissing(for record: TranscriptionRecord) async -> Bool {
        guard record.audioFileName != nil else { return false }
        guard let directory = await recordingsDirectoryOrNil() else { return false }
        let url = directory.appendingPathComponent("\(record.id.uuidString).m4a")
        return !FileManager.default.fileExists(atPath: url.path)
    }

    func loadAll() async throws -> [TranscriptionRecord] {
        switch await loadOutcome() {
        case .noFile, .noFileButAudioRemains:
            return []
        case .records(let records):
            return records
        case .corrupted:
            // Preserved: the throwing contract is what every existing
            // caller relies on to tell "read failed" from "empty".
            throw StorageError.decodingFailed
        }
    }

    func save(_ record: TranscriptionRecord) async throws {
        // NOT `(try? await loadAll()) ?? []`.
        //
        // A read failure is not an empty library. Swallowing it here
        // meant that one corrupt file turned the next save into a
        // one-record file written over the whole library — total data
        // loss, with a symptom (an empty app) that looks exactly like the
        // user deleted everything themselves. The write must fail loudly
        // instead, so the library is left as it was and the user is told.
        var records = try await loadAll()

        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.insert(record, at: 0)
        }

        try await saveAll(records)
    }

    func delete(id: UUID) async throws {
        var records = try await loadAll()
        records.removeAll { $0.id == id }
        try await saveAll(records)
    }

    /// Fold near-synonym tags into one across the **whole** library,
    /// archived records included. The rewrite itself is `TagMerger`'s, and
    /// is pure; this is the single write.
    ///
    /// Deliberately not a loop over `save(_:)`. `save` re-reads the entire
    /// file and re-encodes all of it on every call, so a merge touching 400
    /// records would be 400 full read-modify-write cycles — and a failure
    /// halfway through would leave a half-merged library that still parses
    /// and still looks intact. `saveAll` writes `.atomic`, so the rewrite
    /// either lands whole or not at all.
    func mergeTags(into target: String, from sources: [String]) async throws {
        guard !sources.isEmpty else { return }
        let records = try await loadAll()
        try await saveAll(TagMerger.merge(records: records, into: target, from: sources))
    }

    /// Merge several groups in one write.
    ///
    /// One merge is a whole-library read and write, so applying thirty
    /// proposals one at a time would rewrite the library thirty times. The
    /// groups are applied in order to the same in-memory copy and the
    /// result is written once.
    ///
    /// A group whose tags an earlier group already consumed is **skipped**,
    /// not applied on top of it: two proposals that disagree about a tag
    /// would otherwise produce a chain of merges the user never agreed to.
    /// The skip is counted and reported, not hidden.
    ///
    /// A group that would change nothing is skipped too — rewriting the
    /// file to produce an identical one is not worth the risk.
    func mergeTags(_ groups: [TagMergeGroup]) async throws -> TagMergeOutcome {
        guard !groups.isEmpty else { return .empty }

        // A library we cannot read is not an empty library (ADR-0007). The
        // storage's own load collapses "no folder" into "no file", so the
        // check has to happen here: without it, an unreachable folder makes
        // every merge look like there was simply nothing to merge, and the
        // merge quietly does nothing.
        // Only when the file comes from the coordinator: an explicit URL
        // (the test seam) is by definition reachable.
        if fileURLOverride == nil {
            let state = await MainActor.run { StorageCoordinator.shared.state }
            Logger.info("mergeTags: storage state = \(state)")
            guard state == .ready else { throw StorageError.libraryUnreachable }
        }

        var records = try await loadAll()
        Logger.info("mergeTags: loaded \(records.count) records")
        var consumed = Set<String>()
        var applied: [TagMergeGroup] = []
        var skipped = 0
        var affected = Set<UUID>()

        for group in groups {
            let sourceKeys = Set(group.sources.map(TagIdentity.key))
            let targetKey = TagIdentity.key(group.target)
            guard !sourceKeys.isEmpty else {
                Logger.info("mergeTags: skipped \(group.target) — no sources")
                skipped += 1
                continue
            }
            guard !sourceKeys.contains(targetKey) else {
                Logger.info("mergeTags: skipped \(group.target) — the target is one of its own sources")
                skipped += 1
                continue
            }
            // An earlier group already took these tags, or already became
            // this tag's spelling — either way this proposal is stale.
            guard sourceKeys.isDisjoint(with: consumed), !consumed.contains(targetKey) else {
                Logger.info("mergeTags: skipped \(group.target) — overlaps an earlier group")
                skipped += 1
                continue
            }

            let touched = records.filter { record in
                record.tagNames.contains { sourceKeys.contains(TagIdentity.key($0)) }
            }
            guard !touched.isEmpty else {
                Logger.info(
                    "mergeTags: skipped \(group.target) — no record carries "
                        + "\(group.sources.joined(separator: ","))"
                )
                skipped += 1
                continue
            }

            records = TagMerger.merge(records: records, into: group.target, from: group.sources)
            consumed.formUnion(sourceKeys)
            consumed.insert(targetKey)
            applied.append(group)
            affected.formUnion(touched.map(\.id))
        }

        guard !applied.isEmpty else {
            return TagMergeOutcome(applied: [], skipped: skipped, affectedNotes: 0)
        }
        try await saveAll(records)
        return TagMergeOutcome(applied: applied, skipped: skipped, affectedNotes: affected.count)
    }

    func get(id: UUID) async throws -> TranscriptionRecord? {
        guard await jsonURLOrNil() != nil else { return nil }
        let records = try await loadAll()
        return records.first { $0.id == id }
    }

    private func saveAll(_ records: [TranscriptionRecord]) async throws {
        guard let url = await jsonURLOrNil() else {
            throw StorageError.writeFailed(
                NSError(domain: "TranscriptionStorage", code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Storage not bootstrapped"])
            )
        }
        do {
            let data = try JSONEncoder().encode(records)
            try data.write(to: url, options: .atomic)
        } catch {
            throw StorageError.writeFailed(error)
        }
    }
}

// MARK: - Related notes

/// Satisfies `RecordsSource` for `RelatedNotesService.link(for:)`, which only
/// needs the read path. The actor-isolated `loadAll()` satisfies the async
/// requirement unchanged.
extension TranscriptionStorage: RecordsSource {}
