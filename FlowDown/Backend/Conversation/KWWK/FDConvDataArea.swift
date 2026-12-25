import Foundation
import os
import Storage

/// The data area of FlowDown 6.0 (`DataArea`): conversation packages and small files are kept in the data area
/// (`<container>/FlowDown/` when iCloud Drive is available and the sync setting is on,
/// `Application Support/FlowDown/LocalData/` otherwise).
///
/// The main thread never waits for opening or switching: opening, container lookup, and live root switches on
/// `.NSUbiquityIdentityDidChange` all execute off the main thread.
enum FDConvDataArea {
    private struct State {
        var opened: DataAreaSetup.Result?
        /// The last opening failed (and none has worked since): the folder of conversations is not known.
        var failed = false
        var identityObserver: NSObjectProtocol?
        var environmentProvider: @Sendable (Bool) -> DataAreaEnvironment = { FDConvDataArea.currentICloudEnvironment(syncEnabled: $0) }
        /// The token of `environmentProvider`, without looking up the container, which can take long.
        var identityTokenProvider: @Sendable () -> Data? = { FDConvDataArea.currentIdentityToken() }
        var directoriesProvider: @Sendable () throws -> LocalDirectories = { try FDConvDataArea.defaultDirectories() }
        var versionProviderFactory: @Sendable () -> any DataAreaVersionProvider = { FileVersionProvider() }
        var fileProviderContainerURLProvider: @Sendable () -> URL? = { FileProviderBridgeContract.appGroupContainerURL() }
    }

    /// Resolves the production `LocalDirectories`: on iOS, stores `LocalData` in the App Group container so
    /// `FlowDownFileProvider` can read and edit local conversations and cloud models directly; on Mac Catalyst, keeps
    /// `Application Support/FlowDown/LocalData`.
    static func defaultDirectories(
        appGroupContainerURL: URL? = FileProviderBridgeContract.appGroupContainerURL(),
    ) throws -> LocalDirectories {
        #if !targetEnvironment(macCatalyst)
            let sharedLocalData = appGroupContainerURL.map(FileProviderBridgeContract.sharedLocalDataURL(containerURL:))
            return try LocalDirectories.standard(sharedLocalData: sharedLocalData)
        #else
            return try LocalDirectories.standard()
        #endif
    }

    private static func currentICloudEnvironment(syncEnabled: Bool) -> DataAreaEnvironment {
        #if DEBUG
            if let environment = DebugICloudFolder.environment(syncEnabled: syncEnabled) { return environment }
        #endif
        return DataAreaEnvironment.current(containerIdentifier: CloudKitConfig.containerIdentifier, syncEnabled: syncEnabled)
    }

    private static func currentIdentityToken() -> Data? {
        #if DEBUG
            if let environment = DebugICloudFolder.environment(syncEnabled: true) { return environment.ubiquityIdentityToken }
        #endif
        return DataAreaEnvironment.archivedIdentityToken()
    }

    /// Whether `area` is the open data area and the iCloud account is still the one it was opened for. The account can
    /// change before `NSUbiquityIdentityDidChange` is handled, and its data can then be at the same path. Not on the main thread.
    static func isStillCurrent(_ area: any DataArea) -> Bool {
        guard let opened = activeResult, opened.area === area else { return false }
        guard opened.area.kind == .iCloud, let token = opened.state.ubiquityIdentityToken else { return true }
        return DataAreaAccountIdentity.tokensEqual(token, state.withLock { $0.identityTokenProvider }())
    }

    /// The archived identity token of the iCloud account signed in now; nil when there is none.
    static var accountToken: Data? { state.withLock { $0.identityTokenProvider }() }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    /// One opening/reopening at a time; never asked for on the main thread (`DataAreaQueue.offMain` asserts in DEBUG).
    private static let setupQueue = DispatchQueue(label: "wiki.qaq.flowdown.data-area.setup", qos: .userInitiated)

    /// Injectable environment provider for tests (defaults to `DataAreaEnvironment.current(...)`).
    static var environmentProvider: @Sendable (Bool) -> DataAreaEnvironment {
        get { state.withLock { $0.environmentProvider } }
        set {
            state.withLock {
                $0.environmentProvider = newValue
                $0.identityTokenProvider = { newValue(true).ubiquityIdentityToken }
            }
        }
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

    /// Injectable App Group container lookup for File Provider state publication (defaults to `FileProviderBridgeContract.appGroupContainerURL()`).
    static var fileProviderContainerURLProvider: @Sendable () -> URL? {
        get { state.withLock { $0.fileProviderContainerURLProvider } }
        set { state.withLock { $0.fileProviderContainerURLProvider = newValue } }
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

    /// The folder of conversations as it is known now, without waiting: the data area's once it is open, `opening`
    /// until then, or `unavailable` when it could not be opened.
    static func rootState() -> FDConvSession.RootState {
        state.withLock { s in
            if let opened = s.opened { return .ready(opened.area.conversationsURL) }
            return s.failed ? .unavailable : .opening
        }
    }

    /// The folder of conversations: the data area's `Conversations/` (opened when it was not yet). Local state
    /// (reply drafts, pending deletions) is kept in `Application Support/FlowDown/Local/`.
    static func conversationsRoot() throws -> URL {
        if FDConvSession.isCheckingRootStateWithoutWaiting {
            switch rootState() {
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
                let directories: LocalDirectories
                let result: DataAreaSetup.Result
                do {
                    directories = try dirProvider()
                    result = try DataAreaSetup.run(
                        environment: environment,
                        directories: directories,
                        versions: versionsFactory(),
                        recordsMove: true,
                    )
                } catch {
                    state.withLock { if $0.opened == nil { $0.failed = true } }
                    publishFileProviderLanguage()
                    throw error
                }
                DataAreaMigrationCoordinator.shared.willOpen(result.area)
                let goesOnErasing = DataEraser.shared.willOpen(result.area, token: result.state.ubiquityIdentityToken)
                state.withLock { s in
                    s.opened = result
                    s.failed = false
                }
                if goesOnErasing { DataEraser.shared.goOnAfterOpening() }
                DataAreaSwitchCoordinator.shared.loadWaitingMove(for: result, directories: directories)
                publishFileProviderActiveAreaState(for: result, environment: environment, directories: directories)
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
                DataAreaMigrationCoordinator.shared.willOpen(result.area)
                let goesOnErasing = DataEraser.shared.willOpen(result.area, token: result.state.ubiquityIdentityToken)
                state.withLock { s in
                    s.opened = result
                    s.failed = false
                }
                if goesOnErasing { DataEraser.shared.goOnAfterOpening() }
                DataAreaSwitchCoordinator.shared.loadWaitingMove(for: result, directories: resolvedDirectories)
                publishFileProviderActiveAreaState(for: result, environment: resolvedEnvironment, directories: resolvedDirectories)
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
            s.environmentProvider = { FDConvDataArea.currentICloudEnvironment(syncEnabled: $0) }
            s.identityTokenProvider = { FDConvDataArea.currentIdentityToken() }
            s.directoriesProvider = { try FDConvDataArea.defaultDirectories() }
            s.versionProviderFactory = { FileVersionProvider() }
            s.fileProviderContainerURLProvider = { FileProviderBridgeContract.appGroupContainerURL() }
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

    /// Writes the active data area snapshot (`active-area.json`) atomically to the shared App Group state directory
    /// and signals the File Provider domain on iOS so Files always reflects the active local/iCloud data area.
    private static func publishFileProviderActiveAreaState(
        for result: DataAreaSetup.Result,
        environment: DataAreaEnvironment,
        directories: LocalDirectories,
    ) {
        #if !targetEnvironment(macCatalyst)
            let containerProvider = state.withLock { $0.fileProviderContainerURLProvider }
            if let containerURL = containerProvider() {
                let stateURL = FileProviderBridgeContract.activeAreaStateURL(containerURL: containerURL)
                let areaId = openFilesCopy(for: result, environment: environment, directories: directories, containerURL: containerURL)
                let activeState = FileProviderActiveAreaState(
                    version: FileProviderActiveAreaState.currentVersion,
                    kind: result.area.kind,
                    isDebug: environment.isDebug,
                    iCloudFolderName: DataAreaLayout.iCloudFolderName(isDebug: environment.isDebug),
                    updatedAtMs: ConversationTimestamp.milliseconds(of: Date()),
                    language: Bundle.main.preferredLocalizations.first,
                    areaId: areaId,
                )
                do {
                    try activeState.write(to: stateURL)
                } catch {
                    Logger.app.errorFile("[FileProvider] cannot write active-area.json: \(error.logCode)")
                }
            }
            SharedFilesDomain.signalChanges()
        #endif
    }

    #if !targetEnvironment(macCatalyst)
        /// Whose data Files gets from now on: nil for local data. What Files has of another account goes first, with the
        /// changes made there that were not carried out.
        private static func openFilesCopy(
            for result: DataAreaSetup.Result, environment: DataAreaEnvironment, directories: LocalDirectories, containerURL: URL,
        ) -> String? {
            var areaId: String?
            var isOtherAccount = false
            do {
                let folderName = DataAreaLayout.iCloudFolderName(isDebug: environment.isDebug)
                let identity = try FilesAreaIdentity.resolve(state: result.state, folderName: folderName, local: directories.local)
                areaId = identity.id
                isOtherAccount = identity.replaced != nil
                // Each time, not only when the account changes: the app may have been stopped before they were gone.
                if let areaId {
                    let count = FilesRequestStore(containerURL: containerURL).removeAll(exceptFor: areaId)
                    if isOtherAccount || count > 0 { Logger.app.infoFile("[FilesCopy] another iCloud account: \(count) changes from Files dropped") }
                }
            } catch {
                Logger.app.errorFile("[FilesCopy] no copy for Files, whose data it is cannot be kept: \(error.logCode)")
            }
            FilesCopyKeeper.shared.open(area: result.area, areaId: areaId, isOtherAccount: isOtherAccount, containerURL: containerURL)
            return areaId
        }
    #endif

    /// When the data area cannot be opened at launch, the state published last time stays, except for the language.
    private static func publishFileProviderLanguage() {
        #if !targetEnvironment(macCatalyst)
            guard let containerURL = fileProviderContainerURLProvider() else { return }
            let stateURL = FileProviderBridgeContract.activeAreaStateURL(containerURL: containerURL)
            let language = Bundle.main.preferredLocalizations.first
            guard var published = FileProviderActiveAreaState.read(from: stateURL), published.language != language else { return }
            published.language = language
            do { try published.write(to: stateURL) } catch {
                Logger.app.errorFile("[FileProvider] cannot write active-area.json: \(error.logCode)")
            }
            SharedFilesDomain.signalChanges()
        #endif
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
                Task.detached(priority: .userInitiated) {
                    await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
                }
            }
        }
    }
}
