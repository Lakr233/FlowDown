import Foundation
import os

/// Where an open conversation's package is now. Its place can change while it is open: renamed or moved in Files or by
/// another device, or deleted there. Every piece of file work asks for the place as it runs (`withPackage`), never for
/// one taken earlier, so a write handed over before a move goes into the package at its new place, and a write after a
/// delete fails instead of making the package again.
///
/// A package that is not where it was is looked up by its conversation's id (`FDConvStore.existingPackage`); one found
/// nowhere under `root` is gone (`StoreError.missingPackage`) until it is found again. A package moved out of the folder of
/// conversations (the trash included) counts as gone.
public final class ConversationPackageLocation: @unchecked Sendable {
    public enum Change: Equatable, Sendable {
        /// The package is at `to` now. `byPresenter`: its file presenter was told, and follows it already.
        case moved(from: URL, to: URL, byPresenter: Bool)
        /// The package is nowhere under the folder of conversations.
        case missing
    }

    public let conversationId: String
    public let root: URL

    static let confirmationDelay: TimeInterval = 0.2

    private struct State {
        var url: URL
        /// The place is known to hold this conversation; otherwise its header is read before it is used again.
        var isTrusted = true
        var isMissing = false
        var onChange: (@Sendable (Change) -> Void)?
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(conversationId: String, package: URL, root: URL) {
        self.conversationId = conversationId.lowercased()
        self.root = root
        state = OSAllocatedUnfairLock(initialState: State(url: package))
    }

    /// Where the package was last known to be.
    public var url: URL { state.withLock { $0.url } }
    /// Looked for and found nowhere.
    public var isMissing: Bool { state.withLock { $0.isMissing } }
    /// Told once for each change, on whatever thread found it.
    public var onChange: (@Sendable (Change) -> Void)? {
        get { state.withLock { $0.onChange } }
        set { state.withLock { $0.onChange = newValue } }
    }

    /// Where the package is now. Metadata only while it is where it was; otherwise it is looked for by its header. Off the
    /// main thread, outside any coordinated access. Throws `StoreError.missingPackage` when it is nowhere.
    public func resolve() throws -> URL {
        let (known, isTrusted) = state.withLock { ($0.url, $0.isTrusted) }
        let status = FDConvStore.packageStatus(of: known)
        if status != .missing {
            // A package whose header cannot be read is still taken for this conversation's: opening it says what is wrong.
            if isTrusted || status == .notDownloaded { return found(at: known) }
            if FDConvStore.conversationId(ofPackage: known).map({ $0 == conversationId }) ?? true { return found(at: known) }
        }
        if let elsewhere = FDConvStore.existingPackage(conversationId: conversationId, root: root) { return found(at: elsewhere) }
        if !isMissing {
            // One being replaced or moved is nowhere for a moment: looked for once more before it counts as gone.
            Thread.sleep(forTimeInterval: Self.confirmationDelay)
            let retryStatus = FDConvStore.packageStatus(of: known)
            if retryStatus != .missing,
               retryStatus == .notDownloaded || (FDConvStore.conversationId(ofPackage: known).map({ $0 == conversationId }) ?? true) { return found(at: known) }
            if let elsewhere = FDConvStore.existingPackage(conversationId: conversationId, root: root) { return found(at: elsewhere) }
        }
        let tell = state.withLock { state -> (@Sendable (Change) -> Void)? in
            state.isTrusted = false
            guard !state.isMissing else { return nil }
            state.isMissing = true
            return state.onChange ?? { _ in }
        }
        if let tell {
            Logger.database.errorFile("[KWWK] the file of conversation \(conversationId) is gone from \(known.lastPathComponent): nothing is written until it is back")
            tell(.missing)
        }
        throw FDConvStore.StoreError.missingPackage(conversationId)
    }

    /// Runs `work` with the package where it is now, once more when it moved in between (`work` failed on a package that
    /// is not there any more).
    func withPackage<T>(_ work: (URL) throws -> T) throws -> T {
        let package = try resolve()
        do { return try work(package) } catch {
            guard FDConvStore.packageStatus(of: package) == .missing else { throw error }
            return try work(resolve())
        }
    }

    /// The package's file presenter was told it is at `url` now. A place outside the folder of conversations is not
    /// followed: the next `resolve` looks for the package and finds it gone.
    func presenterMoved(to url: URL) {
        guard let path = Self.path(of: url, in: root) else {
            Logger.database.infoFile("[KWWK] the file of conversation \(conversationId) was moved out of the folder of conversations")
            distrust()
            return
        }
        _ = found(at: root.appendingPathComponent(path, isDirectory: true), byPresenter: true)
    }

    /// The place may not hold this conversation any more (deleted, replaced by another): looked at again before it is used.
    func distrust() { state.withLock { $0.isTrusted = false } }

    private func found(at url: URL, byPresenter: Bool = false) -> URL {
        // One spelling of a place (`/private/var` and `/var`), so comparing places works.
        let place = Self.path(of: url, in: root).map { root.appendingPathComponent($0, isDirectory: true) } ?? url
        let (from, tell) = state.withLock { state -> (URL, (@Sendable (Change) -> Void)?) in
            let from = state.url
            state.isMissing = false
            state.isTrusted = true
            guard from.standardizedFileURL.path != place.standardizedFileURL.path else { return (from, nil) }
            state.url = place
            return (from, state.onChange ?? { _ in })
        }
        guard let tell else { return from }
        Logger.database.infoFile("[KWWK] the file of conversation \(conversationId) moved from \(from.lastPathComponent) to \(place.lastPathComponent), writing goes on there")
        tell(.moved(from: from, to: place, byPresenter: byPresenter))
        return place
    }

    /// The path of `url` under `root`; nil when it is elsewhere or in a hidden folder (the trash).
    static func path(of url: URL, in root: URL) -> String? {
        let path = FDConvStore.relativePath(ofPackage: url, root: root)
            ?? FDConvStore.relativePath(ofPackage: url.resolvingSymlinksInPath(), root: root.resolvingSymlinksInPath())
        guard let path, !path.isEmpty, !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
        return path
    }
}
