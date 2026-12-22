import Foundation
import os

/// A local data area as last looked at, and the folders watched for changes: `Conversations/`, its month and day folders,
/// the open conversations' packages, and `Deleted/`. An event lists only the folder it came from, metadata only.
///
/// Used on one serial queue, except `stop()`. Folders beyond `descriptorLimit` (the oldest) are not watched: coordinated
/// changes there still arrive through the scanner's file presenters, others with the next `check(.everything)`.
final class LocalPackageTree: @unchecked Sendable {
    /// What to look at again.
    enum Place: Hashable, Sendable {
        case everything
        case months
        case month(String)
        /// `<month>/<day>`.
        case day(String)
        /// `<month>/<day>/<name>.fdconv`.
        case package(String)
        case markers
    }

    /// An iOS process has 256 descriptors for everything it does.
    static let defaultDescriptorLimit = 112
    /// Kept free of day folders, for open conversations (two each).
    private static let reservedForOpen = 16

    private struct Known: Equatable {
        var snapshot: DataAreaPackageSnapshot
        var packageInode: UInt64
        var jsonlInode: UInt64
    }

    private enum Watch: Hashable {
        case root, deleted
        case month(String)
        case day(String)
        case package(String)
        case jsonl(String)
    }

    private struct Watched {
        let source: any DispatchSourceFileSystemObject
        let inode: UInt64
    }

    private struct Sources {
        var stopped = false
        var byWatch: [Watch: Watched] = [:]
    }

    private let conversationsURL: URL
    private let deletedURL: URL
    private let queue: DispatchQueue
    private let limit: Int
    private let onEvent: @Sendable (Place) -> Void
    private let sources = OSAllocatedUnfairLock(uncheckedState: Sources())

    private var months: [String: Set<String>] = [:]
    private var days: [String: [String: Known]] = [:]
    /// Lowercased conversation id → whether its marker is downloaded.
    private var markers: [String: Bool] = [:]
    /// Package folders without their jsonl (being copied in, or damaged): looked at again by the scanner.
    private(set) var incomplete: Set<String> = []
    private var open: Set<String> = []

    /// Descriptors every tree of the process has open now (tests).
    static var openDescriptorCount: Int { openDescriptors.withLock { $0 } }
    private static let openDescriptors = OSAllocatedUnfairLock(initialState: 0)

    init(conversationsURL: URL, deletedURL: URL, queue: DispatchQueue, descriptorLimit: Int, onEvent: @escaping @Sendable (Place) -> Void) {
        self.conversationsURL = conversationsURL
        self.deletedURL = deletedURL
        self.queue = queue
        limit = descriptorLimit
        self.onEvent = onEvent
    }

    deinit { stop() }

    // MARK: Looking

    /// Everything as it was last looked at.
    var discovery: DataAreaDiscovery {
        DataAreaDiscovery(
            packages: days.values.flatMap(\.values).map(\.snapshot).sorted(by: LocalDirectoryPackageScanner.isNewerPackage),
            deletedIds: Set(markers.filter(\.value).keys),
            undownloadedDeletedIds: Set(markers.filter { !$0.value }.keys),
        )
    }

    /// Looks at `places` again and returns what is different from the last look.
    func check(_ places: Set<Place>) -> DataAreaDelta {
        var delta = DataAreaDelta()
        if places.contains(.everything) {
            listMonths(deep: true, into: &delta)
            listMarkers(into: &delta)
        } else {
            if places.contains(.months) { listMonths(deep: false, into: &delta) }
            if places.contains(.markers) { listMarkers(into: &delta) }
            for case let .month(month) in places { listMonth(month, deep: true, into: &delta) }
            for case let .day(day) in places { listDay(day, into: &delta) }
            for case let .package(path) in places { lookAtPackage(path, into: &delta) }
        }
        // Listed twice in one look: the last answer counts.
        let present = Set(delta.packages.map(\.relativePath))
        delta.removedPaths.subtract(present)
        return delta
    }

    private func listMonths(deep: Bool, into delta: inout DataAreaDelta) {
        watch(.root)
        let found = folders(in: conversationsURL)
        for gone in Set(months.keys).subtracting(found) { forgetMonth(gone, into: &delta) }
        // Newest first: the folders used most are watched when there are more than can be.
        for month in found.sorted(by: >) where deep || months[month] == nil { listMonth(month, deep: deep, into: &delta) }
    }

    private func listMonth(_ month: String, deep: Bool, into delta: inout DataAreaDelta) {
        let url = conversationsURL.appendingPathComponent(month, isDirectory: true)
        watch(.month(month))
        guard isFolder(url) else { return forgetMonth(month, into: &delta) }
        let found = folders(in: url)
        let known = months[month] ?? []
        months[month] = found
        for gone in known.subtracting(found) { forgetDay("\(month)/\(gone)", into: &delta) }
        for day in found.sorted(by: >) where deep || !known.contains(day) { listDay("\(month)/\(day)", into: &delta) }
    }

    private func listDay(_ day: String, into delta: inout DataAreaDelta) {
        let url = conversationsURL.appendingPathComponent(day, isDirectory: true)
        watch(.day(day))
        guard isFolder(url) else { return forgetDay(day, into: &delta) }
        let previous = days[day] ?? [:]
        incomplete = incomplete.filter { !$0.hasPrefix(day + "/") }
        var found: [String: Known] = [:]
        for item in DataAreaItems.list(in: url) where item.url.pathExtension == ConversationFileFormat.packageExtension {
            let path = "\(day)/\(item.name)"
            guard let known = look(at: path, status: item.status) else { continue }
            found[path] = known
            note(known, before: previous[path], into: &delta)
        }
        delta.removedPaths.formUnion(Set(previous.keys).subtracting(found.keys))
        days[day] = found
    }

    private func lookAtPackage(_ path: String, into delta: inout DataAreaDelta) {
        guard let slash = path.lastIndex(of: "/") else { return }
        let day = String(path[..<slash])
        let url = conversationsURL.appendingPathComponent(path, isDirectory: true)
        incomplete.remove(path)
        let before = days[day]?[path]
        if open.contains(path) { watchOpen(path) }
        if let known = look(at: path, status: DataAreaItems.status(of: url)) {
            days[day, default: [:]][path] = known
            note(known, before: before, into: &delta)
        } else if before != nil {
            days[day]?[path] = nil
            delta.removedPaths.insert(path)
        }
    }

    private func look(at path: String, status: DataAreaItemStatus) -> Known? {
        let url = conversationsURL.appendingPathComponent(path, isDirectory: true)
        guard let snapshot = LocalDirectoryPackageScanner.snapshot(forPackageURL: url, relativePath: path, packageStatus: status) else {
            if status == .downloaded { incomplete.insert(path) }
            return nil
        }
        return Known(snapshot: snapshot, packageInode: Self.inode(of: url) ?? 0, jsonlInode: Self.inode(of: ConversationPackage.jsonlURL(package: url)) ?? 0)
    }

    private func note(_ known: Known, before: Known?, into delta: inout DataAreaDelta) {
        guard known != before else { return }
        delta.packages.removeAll { $0.relativePath == known.snapshot.relativePath }
        delta.packages.append(known.snapshot)
        if let before, before.snapshot == known.snapshot { delta.replacedPaths.insert(known.snapshot.relativePath) }
    }

    private func listMarkers(into delta: inout DataAreaDelta) {
        watch(.deleted)
        var found: [String: Bool] = [:]
        for item in DataAreaItems.list(in: deletedURL) where !item.isDirectory && item.status != .missing {
            let id = item.name.lowercased()
            guard ConversationDeletion.isValidMarkerConversationId(id) else { continue }
            found[id] = item.status == .downloaded
        }
        for (id, downloaded) in found where markers[id] != downloaded {
            if downloaded { delta.addedDeletedIds.insert(id) } else { delta.undownloadedDeletedIds.insert(id) }
        }
        for (id, downloaded) in markers where downloaded && found[id] != true { delta.removedDeletedIds.insert(id) }
        markers = found
    }

    private func forgetMonth(_ month: String, into delta: inout DataAreaDelta) {
        for day in months[month] ?? [] { forgetDay("\(month)/\(day)", into: &delta) }
        months[month] = nil
        unwatch(.month(month))
    }

    private func forgetDay(_ day: String, into delta: inout DataAreaDelta) {
        delta.removedPaths.formUnion((days[day] ?? [:]).keys)
        days[day] = nil
        incomplete = incomplete.filter { !$0.hasPrefix(day + "/") }
        unwatch(.day(day))
    }

    private func folders(in url: URL) -> Set<String> {
        Set(DataAreaItems.list(in: url).filter { $0.isDirectory && $0.status == .downloaded }.map(\.name))
    }

    private func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func inode(of url: URL) -> UInt64? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? UInt64(info.st_ino) : nil
    }

    // MARK: Watching

    /// The packages of open conversations, watched with their jsonl: a write inside a package is not seen by its folder.
    func setOpenPackages(_ paths: Set<String>) {
        for path in open.subtracting(paths) {
            unwatch(.package(path))
            unwatch(.jsonl(path))
        }
        open = paths
        for path in paths.sorted(by: >) { watchOpen(path) }
    }

    private func watchOpen(_ path: String) {
        watch(.package(path))
        watch(.jsonl(path))
    }

    private func url(of watch: Watch) -> URL {
        switch watch {
        case .root: conversationsURL
        case .deleted: deletedURL
        case let .month(path), let .day(path), let .package(path): conversationsURL.appendingPathComponent(path, isDirectory: true)
        case let .jsonl(path): ConversationPackage.jsonlURL(package: conversationsURL.appendingPathComponent(path, isDirectory: true))
        }
    }

    private static func place(of watch: Watch) -> Place {
        switch watch {
        case .root: .months
        case .deleted: .markers
        case let .month(month): .month(month)
        case let .day(day): .day(day)
        case let .package(path), let .jsonl(path): .package(path)
        }
    }

    /// Watches the item under its name now: one replaced by another is watched anew.
    private func watch(_ item: Watch) {
        let path = url(of: item).path
        let current = Self.inode(of: url(of: item))
        let isWatched = sources.withLockUnchecked { s -> Bool in
            guard let watched = s.byWatch[item] else { return s.stopped }
            guard watched.inode != current else { return true }
            s.byWatch[item] = nil
            watched.source.cancel()
            return s.stopped
        }
        guard !isWatched, current != nil, makeRoom(for: item) else { return }
        let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            Darwin.close(descriptor)
            return
        }
        Self.openDescriptors.withLock { $0 += 1 }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename, .revoke, .link], queue: queue,
        )
        let place = Self.place(of: item)
        source.setEventHandler { [onEvent] in onEvent(place) }
        source.setCancelHandler {
            Darwin.close(descriptor)
            Self.openDescriptors.withLock { $0 -= 1 }
        }
        source.resume()
        sources.withLockUnchecked { s in
            guard !s.stopped else { return source.cancel() }
            s.byWatch[item] = Watched(source: source, inode: UInt64(info.st_ino))
        }
    }

    /// Whether `item` may take a descriptor. A newer day folder, or an open conversation, takes the oldest day's.
    private func makeRoom(for item: Watch) -> Bool {
        sources.withLockUnchecked { s in
            let isDay = if case .day = item { true } else { false }
            let openCount = s.byWatch.keys.count {
                switch $0 {
                case .package, .jsonl: true
                default: false
                }
            }
            let reserved = isDay ? max(0, Self.reservedForOpen - openCount) : 0
            guard s.byWatch.count + reserved >= limit else { return true }
            let oldest = s.byWatch.keys.compactMap { if case let .day(day) = $0 { day } else { nil } }.min()
            guard let oldest else { return false }
            if case let .day(day) = item, day <= oldest { return false }
            s.byWatch.removeValue(forKey: .day(oldest))?.source.cancel()
            return true
        }
    }

    private func unwatch(_ item: Watch) {
        sources.withLockUnchecked { $0.byWatch.removeValue(forKey: item)?.source.cancel() }
    }

    /// Closes every descriptor (when their cancel handlers run on the queue). Any thread.
    func stop() {
        sources.withLockUnchecked { s in
            s.stopped = true
            for watched in s.byWatch.values { watched.source.cancel() }
            s.byWatch.removeAll()
        }
    }
}
