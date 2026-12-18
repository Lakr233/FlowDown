import Foundation
import Storage

/// The data area of the 6.0 path (step 3, commit 2; `DataArea`): with the development switch on, the conversation
/// packages are kept in the data area's `Conversations/`, in iCloud when it is available and the sync setting is on,
/// on this device otherwise (`DataAreaChooser`). It is opened once (`prepare`), at launch off the main thread and in any
/// case before a package is touched: the local state step 2 kept with the packages moves to `Local/`, step 2's packages
/// move into the data area (`StepTwoFiles`). With the switch off nothing here runs and the folder of conversations is
/// step 2's, as before.
///
/// The main thread never waits for the opening (step 3, commit 3.5; Ato 5711 item 1): it can take seconds (the iCloud
/// container looked up, `format.json` waited for up to 5 s while iCloud downloads it, step 2's files moved). The main
/// thread asks where things stand (`rootState`); what needs the folder before it is known runs on a conversation's queue,
/// which waits for it there, or once the launch has listed the conversation files
/// (`ConversationManager.whenConversationFilesListed`).
enum FDConvDataArea {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var opened: DataAreaSetup.Result?
    /// The last opening failed (and none has worked since): the folder of conversations is not known.
    private nonisolated(unsafe) static var failed = false
    private nonisolated(unsafe) static var identityObserver: NSObjectProtocol?
    /// One opening at a time; never asked for on the main thread (`DataAreaQueue.offMain` asserts it in DEBUG).
    private static let setupQueue = DispatchQueue(label: "wiki.qaq.flowdown.data-area.setup", qos: .userInitiated)

    /// The folder of conversations as it is known now, without waiting: step 2's with the switch off, the data area's
    /// once it is open, `opening` until then, `unavailable` when it could not be opened.
    static func rootState(switchOn: Bool = KWWKPathSwitch.isEnabled()) -> FDConvSession.RootState {
        guard switchOn else { return (try? conversationsRoot(switchOn: false)).map { .ready($0) } ?? .unavailable }
        return lock.withLock {
            if let opened { return .ready(opened.area.conversationsURL) }
            return failed ? .unavailable : .opening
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

    /// Opens the data area once (`DataAreaSetup.run`) and keeps it for the launch.
    @discardableResult
    static func prepare() throws -> DataAreaSetup.Result {
        if let opened = lock.withLock({ opened }) { return opened }
        return try DataAreaQueue.offMain("open the data area") {
            try setupQueue.sync {
                if let opened = lock.withLock({ opened }) { return opened }
                let environment = DataAreaEnvironment.current(containerIdentifier: CloudKitConfig.containerIdentifier)
                let result: DataAreaSetup.Result
                do { result = try DataAreaSetup.run(environment: environment, directories: LocalDirectories.standard()) } catch {
                    lock.withLock { failed = true }
                    throw error
                }
                lock.withLock {
                    opened = result
                    failed = false
                }
                observeAccountChanges()
                return result
            }
        }
    }

    /// The iCloud account changing while the app runs (sign-out, another account): the data area it would choose now is
    /// compared with the one in use, and a change is reported (`DataAreaSetup.rootDidChange`); switching over is commit 6's.
    private static func observeAccountChanges() {
        lock.withLock {
            guard identityObserver == nil else { return }
            identityObserver = NotificationCenter.default.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: nil) { _ in
                setupQueue.async {
                    guard let current = lock.withLock({ opened }), let directories = try? LocalDirectories.standard() else { return }
                    let environment = DataAreaEnvironment.current(containerIdentifier: CloudKitConfig.containerIdentifier)
                    let chosen = DataAreaChooser.choose(environment, directories: directories)
                    guard chosen.identity != current.state.identity else { return }
                    let change = DataAreaRootChange(
                        previous: current.state,
                        current: DataAreaState(kind: chosen.kind, identity: chosen.identity, formatVersion: current.state.formatVersion),
                    )
                    Logger.app.infoFile("[DataArea] the iCloud account changed: the data area would be \(chosen.identity), \(current.state.identity) stays in use until the next launch")
                    NotificationCenter.default.post(name: DataAreaSetup.rootDidChange, object: change)
                }
            }
        }
    }
}
