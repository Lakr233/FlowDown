import Foundation

/// Adds the conversations of a set-aside database that the data area does not have. What is there stays as it is, what was
/// deleted stays deleted, and nothing is recorded: a second run finds that everything is there.
public struct SetAsideDatabaseImporter: Sendable {
    public struct Result: Equatable, Sendable {
        public var added = 0
        /// Conversations that are missing here and could not be read, as far as that is known.
        public var unreadable = 0
        /// Conversations that are missing here and were left out, because they are still to be moved (`leavesOut`).
        public var leftToMigration = 0
        /// The database failed the check: also what was added may not be whole.
        public var isDamaged = false
    }

    private enum Place { case missing, here, toBeMoved }

    let reader: LegacySQLiteReader
    let area: any DataArea
    let localModels: [String: String]
    /// Lowercased ids that are not added: they are still to be moved from the 5.x database in use, which has them newer.
    let leavesOut: Set<String>
    /// The short ids only iCloud has.
    let onlyInICloud: Set<String>
    let reconciler: ConversationIndexReconciler?
    /// Asked right before each conversation is written; throws when nothing may be written into `area` any more.
    let checkArea: @Sendable () throws -> Void

    public init(
        reader: LegacySQLiteReader,
        area: any DataArea,
        localModels: [String: String],
        leavesOut: Set<String>,
        onlyInICloud: Set<String>,
        reconciler: ConversationIndexReconciler?,
        checkArea: @escaping @Sendable () throws -> Void,
    ) {
        self.reader = reader
        self.area = area
        self.localModels = localModels
        self.leavesOut = leavesOut
        self.onlyInICloud = onlyInICloud
        self.reconciler = reconciler
        self.checkArea = checkArea
    }

    public func run() async throws -> Result {
        let source = try reader.legacyReadableConversations()
        let packages = FDConvStore.PackageListing(root: area.conversationsURL)
        let models = modelLookup()
        var result = Result()
        result.isDamaged = source.damage != nil
        var seen: Set<String> = []

        for summary in source.summaries.sorted(by: { $0.creation > $1.creation }) where !summary.removed {
            let lower = summary.objectId.lowercased()
            guard seen.insert(lower).inserted else { continue }
            let place = place(of: lower, packages: packages)
            if place == .toBeMoved { result.leftToMigration += 1 }
            guard place == .missing else { continue }
            let converted: ConvertedConversation
            do {
                converted = try autoreleasepool {
                    guard let snapshot = try reader.legacyConversationSnapshot(identifier: summary.objectId) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    return try LegacyConversationConverter.convert(snapshot, models: models)
                }
            } catch {
                Logger.database.errorFile("[SetAside] cannot read conversation \(lower): \(error.logCode)")
                result.unreadable += 1
                continue
            }
            guard !converted.isDeleted else { continue }
            if try await add(converted, id: lower, packages: packages) { result.added += 1 }
        }

        let lost = (source.damage?.unreadableIds ?? []).subtracting(seen)
        result.unreadable += lost.filter { place(of: $0, packages: packages) == .missing }.count
        if source.damage?.hasUnknownLoss == true, result.unreadable == 0 { result.unreadable = 1 }
        Logger.database.infoFile("[SetAside] \(reader.databaseDir.lastPathComponent): added \(result.added), unreadable \(result.unreadable), left to the migration \(result.leftToMigration), damaged \(result.isDamaged)")
        return result
    }

    private func add(_ converted: ConvertedConversation, id: String, packages: FDConvStore.PackageListing) async throws -> Bool {
        try await DataAreaQueue.conversation(id).perform {
            if case let .readOnly(version) = area.access {
                throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version)
            }
            let package = area.conversationsURL.appendingPathComponent(converted.relativePath, isDirectory: true)
            // It may have come from iCloud, or been deleted, since the first look.
            guard place(of: id, packages: packages) == .missing, FDConvStore.packageStatus(of: package) == .missing else { return false }
            try checkArea()
            try DataAreaMigrationOrchestrator.writeAndVerifyConversation(
                converted: converted, packageURL: package, area: area, existedBefore: false,
            )
            reconciler?.reconcilePackage(at: package)
            return true
        }
    }

    private func place(of id: String, packages: FDConvStore.PackageListing) -> Place {
        isHere(id, packages: packages) ? .here : leavesOut.contains(id) ? .toBeMoved : .missing
    }

    /// Whether the conversation is here in any state, may be, or was deleted.
    private func isHere(_ id: String, packages: FDConvStore.PackageListing) -> Bool {
        if onlyInICloud.contains(ConversationPackage.shortId(id)) { return true }
        let marker = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)
        if ConversationDeletion.marker(at: marker) != nil { return true }
        if packages.package(of: id) != nil { return true }
        // Without its jsonl, which is written last, it is what an interruption left, and is written to its end.
        if let damaged = packages.damagedPackage(of: id), FDConvStore.packageStatus(of: damaged) != .missing { return true }
        if !packages.notDownloadedCandidates(for: id).isEmpty { return true }
        // Only the index knows whose a damaged package is that the user named.
        guard let entry = try? reconciler?.index.entry(id: id), !entry.isPlaceholderId else { return false }
        return FDConvStore.packageStatus(of: area.conversationsURL.appendingPathComponent(entry.packagePath, isDirectory: true)) != .missing
    }

    private func modelLookup() -> LegacyConversationConverter.ModelLookup {
        if let lookup = try? reader.legacyModelLookup(localModels: localModels) { return lookup }
        // Only the names under the replies are missing then.
        let local = localModels.mapValues { LegacyModelInfo(model: $0, provider: LegacyModelInfo.localProvider, api: "") }
        return { local[$0] }
    }
}
