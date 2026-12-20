import Foundation
import os
import Storage

/// The data area of the 6.0 path (step 3, commits 2 and 6; `DataArea`): with the development switch on, the
/// conversation packages and small files are kept in the data area (`<container>/FlowDown/` when iCloud Drive is
/// available and the sync setting is on, `Application Support/FlowDown/LocalData/` otherwise). With the switch off
/// nothing here runs and the folder of conversations is step 2's, as before.
///
/// The main thread never waits for opening or switching (step 3, commit 3.5; Ato 5711 item 1): opening, container
/// lookup, and live root switches on `.NSUbiquityIdentityDidChange` all execute off the main thread.
enum FDConvDataArea {
    private struct State {
        var opened: DataAreaSetup.Result?
        /// The last opening failed (and none has worked since): the folder of conversations is not known.
        var failed = false
        var identityObserver: NSObjectProtocol?
        var environmentProvider: @Sendable (Bool) -> DataAreaEnvironment = { syncEnabled in
            DataAreaEnvironment.current(containerIdentifier: CloudKitConfig.containerIdentifier, syncEnabled: syncEnabled)
        }
        var directoriesProvider: @Sendable () throws -> LocalDirectories = { try LocalDirectories.standard() }
        var versionProviderFactory: @Sendable () -> any DataAreaVersionProvider = { FileVersionProvider() }
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    /// One opening/reopening at a time; never asked for on the main thread (`DataAreaQueue.offMain` asserts in DEBUG).
    private static let setupQueue = DispatchQueue(label: "wiki.qaq.flowdown.data-area.setup", qos: .userInitiated)

    /// Injectable environment provider for tests (defaults to `DataAreaEnvironment.current(...)`).
    static var environmentProvider: @Sendable (Bool) -> DataAreaEnvironment {
        get { state.withLock { $0.environmentProvider } }
        set { state.withLock { $0.environmentProvider = newValue } }
    }

    /// Injectable `LocalDirectories` provider for tests (defaults to `LocalDirectories.standard()`).
    static var directoriesProvider: @Sendable () throws -> LocalDirectories {
        get { state.withLock { $0.directoriesProvider } }
        set { state.withLock { $0.directoriesProvider = newValue } }
    }

    /// Injectable `DataAreaVersionProvider` factory for tests (defaults to `FileVersionProvider()`).
    static var versionProviderFactory: @Sendable () -> any DataAreaVersionProvider {
        get { state.withLock { $0.versionProviderFactory } }
        set { state.withLock { $0.versionProviderFactory = newValue } }
    }

    /// Returns the current environment off-main using `environmentProvider`.
    static func currentEnvironment(syncEnabled: Bool = SyncSettings.isSyncEnabled) -> DataAreaEnvironment {
        let provider = state.withLock { $0.environmentProvider }
        return provider(syncEnabled)
    }

    /// The currently active `DataAreaSetup.Result`, if opened.
    static var activeResult: DataAreaSetup.Result? {
        state.withLock { $0.opened }
    }

    /// The currently active `DataArea`, if opened.
    static var activeArea: (any DataArea)? {
        state.withLock { $0.opened?.area }
    }

    /// The folder of conversations as it is known now, without waiting: step 2's with the switch off, the data area's
    /// once it is open, `opening` until then, `unavailable` when it could not be opened.
    static func rootState(switchOn: Bool = KWWKPathSwitch.isEnabled()) -> FDConvSession.RootState {
        guard switchOn else { return (try? conversationsRoot(switchOn: false)).map { .ready($0) } ?? .unavailable }
        return state.withLock { s in
            if let opened = s.opened { return .ready(opened.area.conversationsURL) }
            return s.failed ? .unavailable : .opening
        }
    }

    /// The folder of conversations: the data area's `Conversations/` with the switch on (the data area opened when it was
    /// not yet), step 2's `Application Support/Conversations/` with it off. Either way the local state (the reply drafts,
    /// the list of deletions in progress) is kept in `Application Support/FlowDown/Local/`. The switch is read as stored
    /// (`KWWKPathSwitch`), not through `ConversationSessionManager.usesConversationFile`, which tests set on the main
    /// thread while the database's queues ask for this folder.
    static func conversationsRoot(switchOn: Bool = KWWKPathSwitch.isEnabled()) throws -> URL {
        guard switchOn else {
            let directories = try LocalDirectories.standard()
            DataAreaRegistry.registerLocalState(directories.local, forConversationsRoot: directories.legacyConversationsRoot)
            return directories.legacyConversationsRoot
        }
        if FDConvSession.isCheckingRootStateWithoutWaiting {
            switch rootState(switchOn: true) {
            case let .ready(url): return url
            case .opening: throw FDConvSession.OpeningWithoutWaiting()
            case .unavailable: throw CocoaError(.fileNoSuchFile)
            }
        }
        return try prepare().area.conversationsURL
    }

    /// Opens the data area once (`DataAreaSetup.run`) and keeps it active until switched or cleared.
    @discardableResult
    static func prepare() throws -> DataAreaSetup.Result {
        if let opened = state.withLock({ $0.opened }) { return opened }
        return try DataAreaQueue.offMain("open the data area") {
            try setupQueue.sync {
                if let opened = state.withLock({ $0.opened }) { return opened }
                let (envProvider, dirProvider, versionsFactory) = state.withLock {
                    ($0.environmentProvider, $0.directoriesProvider, $0.versionProviderFactory)
                }
                let environment = envProvider(SyncSettings.isSyncEnabled)
                let directories = try dirProvider()
                let result: DataAreaSetup.Result
                do {
                    result = try DataAreaSetup.run(
                        environment: environment,
                        directories: directories,
                        versions: versionsFactory(),
                    )
                } catch {
                    state.withLock { if $0.opened == nil { $0.failed = true } }
                    throw error
                }
                state.withLock { s in
                    s.opened = result
                    s.failed = false
                }
                observeAccountChanges()
                Task { @MainActor in DataAreaSyncStatusMonitor.shared.refresh() }
                return result
            }
        }
    }

    /// Reopens the data area for a new environment (sync switch or live iCloud account change), unregistering the
    /// previous root when its path changed. Callers must stop watchers and reconcilers before invoking this.
    @discardableResult
    static func reopen(
        environment: DataAreaEnvironment? = nil,
        directories: LocalDirectories? = nil,
        post: Bool = true,
        formatDownloadWait: TimeInterval = 5,
    ) throws -> DataAreaSetup.Result {
        try DataAreaQueue.offMain("reopen the data area") {
            try setupQueue.sync {
                let (envProvider, dirProvider, versionsFactory, previousArea) = state.withLock {
                    ($0.environmentProvider, $0.directoriesProvider, $0.versionProviderFactory, $0.opened?.area)
                }
                let resolvedEnvironment = environment ?? envProvider(SyncSettings.isSyncEnabled)
                let resolvedDirectories = try directories ?? dirProvider()
                let result: DataAreaSetup.Result
                do {
                    result = try DataAreaSetup.run(
                        environment: resolvedEnvironment,
                        directories: resolvedDirectories,
                        versions: versionsFactory(),
                        post: post,
                        formatDownloadWait: formatDownloadWait,
                    )
                } catch {
                    state.withLock { if $0.opened == nil { $0.failed = true } }
                    throw error
                }
                if let previousArea,
                   previousArea !== result.area,
                   previousArea.rootURL.standardizedFileURL.path != result.area.rootURL.standardizedFileURL.path
                {
                    DataAreaRegistry.unregister(previousArea)
                    DataAreaRegistry.unregisterLocalState(forConversationsRoot: previousArea.conversationsURL)
                    DataAreaRegistry.unregisterIndexDirectory(forConversationsRoot: previousArea.conversationsURL)
                }
                state.withLock { s in
                    s.opened = result
                    s.failed = false
                }
                observeAccountChanges()
                return result
            }
        }
    }

    /// Updates only the cached `DataAreaState` (e.g. refreshing re-archived token bytes for the same iCloud account).
    static func updateActiveState(_ newState: DataAreaState) {
        state.withLock { s in
            guard let current = s.opened else { return }
            s.opened = DataAreaSetup.Result(
                area: current.area,
                state: newState,
                rootChange: current.rootChange,
                moved: current.moved,
            )
        }
    }

    /// Clears and unregisters the active data area (used after wiping iCloud data or resetting local state).
    static func clearActiveArea() {
        let oldArea = state.withLock { s -> (any DataArea)? in
            let area = s.opened?.area
            s.opened = nil
            s.failed = false
            return area
        }
        if let oldArea {
            DataAreaRegistry.unregister(oldArea)
            DataAreaRegistry.unregisterLocalState(forConversationsRoot: oldArea.conversationsURL)
            DataAreaRegistry.unregisterIndexDirectory(forConversationsRoot: oldArea.conversationsURL)
        }
    }

    /// Resets state, observers, and test providers back to production defaults (tests).
    static func resetForTesting() {
        let (oldArea, observer) = state.withLock { s -> ((any DataArea)?, NSObjectProtocol?) in
            let area = s.opened?.area
            let obs = s.identityObserver
            s.opened = nil
            s.failed = false
            s.identityObserver = nil
            s.environmentProvider = { syncEnabled in
                DataAreaEnvironment.current(containerIdentifier: CloudKitConfig.containerIdentifier, syncEnabled: syncEnabled)
            }
            s.directoriesProvider = { try LocalDirectories.standard() }
            s.versionProviderFactory = { FileVersionProvider() }
            return (area, obs)
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if let oldArea {
            DataAreaRegistry.unregister(oldArea)
            DataAreaRegistry.unregisterLocalState(forConversationsRoot: oldArea.conversationsURL)
            DataAreaRegistry.unregisterIndexDirectory(forConversationsRoot: oldArea.conversationsURL)
        }
    }

    /// Observes `.NSUbiquityIdentityDidChange` so an iCloud account switch, sign-out, or sign-in while running
    /// switches data areas live off the main thread via `DataAreaSwitchCoordinator`.
    static func observeAccountChanges() {
        state.withLock { s in
            guard s.identityObserver == nil else { return }
            s.identityObserver = NotificationCenter.default.addObserver(
                forName: .NSUbiquityIdentityDidChange,
                object: nil,
                queue: nil,
            ) { _ in
                guard ConversationSessionManager.usesConversationFile() else { return }
                Task.detached(priority: .userInitiated) {
                    await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
                }
            }
        }
    }
}
