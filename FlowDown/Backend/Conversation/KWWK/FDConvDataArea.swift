import Foundation
import Storage

/// The data area of the 6.0 path (step 3, commit 2; `DataArea`): with the development switch on, the conversation
/// packages are kept in the data area's `Conversations/`, in iCloud when it is available and the sync setting is on,
/// on this device otherwise (`DataAreaChooser`). It is opened once (`prepare`), at launch off the main thread and in any
/// case before a package is touched: the local state step 2 kept with the packages moves to `Local/`, step 2's packages
/// move into the data area (`StepTwoFiles`). With the switch off nothing here runs and the folder of conversations is
/// step 2's, as before.
enum FDConvDataArea {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var opened: DataAreaSetup.Result?
    private nonisolated(unsafe) static var identityObserver: NSObjectProtocol?
    /// One opening at a time; a caller on the main thread waits for it off the main thread (`DataAreaQueue.offMain`).
    private static let setupQueue = DispatchQueue(label: "wiki.qaq.flowdown.data-area.setup", qos: .userInitiated)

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
        return try prepare().area.conversationsURL
    }

    /// Opens the data area once (`DataAreaSetup.run`) and keeps it for the launch.
    @discardableResult
    static func prepare() throws -> DataAreaSetup.Result {
        if let opened = lock.withLock({ opened }) { return opened }
        return try DataAreaQueue.offMain {
            try setupQueue.sync {
                if let opened = lock.withLock({ opened }) { return opened }
                let environment = DataAreaEnvironment.current(containerIdentifier: CloudKitConfig.containerIdentifier)
                let result = try DataAreaSetup.run(environment: environment, directories: LocalDirectories.standard())
                lock.withLock { opened = result }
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
