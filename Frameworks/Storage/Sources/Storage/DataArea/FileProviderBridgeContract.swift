import CoreFoundation
import Darwin
import Foundation
import os

/// Cross-process contract shared between the main `FlowDown` app and the `FlowDownFileProvider` extension.
///
/// All shared storage lives under `<App Group>/FlowDown/`, strictly outside `File Provider Storage/`, so removing
/// or resetting a File Provider domain can never delete user conversations, models, or bridge state.
public enum FileProviderBridgeContract {
    public static let appGroupIdentifier = "group.wiki.qaq"
    public static let darwinDidChangeNotificationName = "wiki.qaq.flowdown.fileprovider.didChange"

    /// Virtual root folder identifiers exposed by `FlowDownFileProvider` in the Files app.
    public static let conversationsContainerIdentifier = "__fd_conversations__"
    public static let cloudModelsContainerIdentifier = "__fd_cloud_models__"
    public static let subscriptionModelsContainerIdentifier = "__fd_subscription_models__"
    public static let localModelsContainerIdentifier = "__fd_local_models__"
    /// Before the path of a folder of conversations, in its identifier.
    public static let conversationFolderPrefix = "convdir:"
    /// Before the path of a conversation's package, in its identifier.
    public static let conversationPackagePrefix = "convpkg:"
    /// Before the path of a conversation's package, in the identifier of the folder that shows what is in it.
    public static let conversationContentsPrefix = "convfold:"

    /// App Group container root (`group.wiki.qaq`), or nil when entitlements are unavailable.
    public static func appGroupContainerURL(fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    /// `<container>/FlowDown/LocalData`: shared local data area when iCloud Sync is off.
    public static func sharedLocalDataURL(containerURL: URL) -> URL {
        containerURL
            .appendingPathComponent("FlowDown", isDirectory: true)
            .appendingPathComponent("LocalData", isDirectory: true)
    }

    /// `<container>/FlowDown/Models.Local`: shared downloaded local MLX model folders.
    public static func sharedLocalModelsURL(containerURL: URL) -> URL {
        containerURL
            .appendingPathComponent("FlowDown", isDirectory: true)
            .appendingPathComponent("Models.Local", isDirectory: true)
    }

    /// In the state folder: what other apps wrote that could not be saved, and why, by item.
    public static let unsavedFolderName = "Unsaved"
    public static let unsavedStateFileName = "unsaved.json"

    /// `<container>/FlowDown/FileProviderState`: bridge metadata directory shared with the File Provider extension.
    public static func stateDirectoryURL(containerURL: URL) -> URL {
        containerURL
            .appendingPathComponent("FlowDown", isDirectory: true)
            .appendingPathComponent("FileProviderState", isDirectory: true)
    }

    /// `<container>/FlowDown/FileProviderState/active-area.json`.
    public static func activeAreaStateURL(containerURL: URL) -> URL {
        stateDirectoryURL(containerURL: containerURL)
            .appendingPathComponent("active-area.json", isDirectory: false)
    }

    /// `<container>/FlowDown/FileProviderState/titles.json`.
    public static func conversationTitlesURL(containerURL: URL) -> URL {
        stateDirectoryURL(containerURL: containerURL)
            .appendingPathComponent("titles.json", isDirectory: false)
    }

    /// `<container>/FlowDown/FileProviderState/local-state`.
    public static func extensionLocalStateURL(containerURL: URL) -> URL {
        stateDirectoryURL(containerURL: containerURL)
            .appendingPathComponent("local-state", isDirectory: true)
    }
}

/// Snapshot of the main app's currently active data area, read by `FlowDownFileProvider`.
public struct FileProviderActiveAreaState: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var kind: DataAreaKind
    public var isDebug: Bool
    public var iCloudFolderName: String
    public var updatedAtMs: Int64
    /// The language the app runs in (`zh-Hans`, `en`), so the extension speaks it too. Nil in states written by a
    /// version that did not publish it yet.
    public var language: String?
    /// Which iCloud account's data the app uses (`FilesAreaIdentity`): only a copy with the same id may be shown. Nil for
    /// local data, and in states written by a version without the copy.
    public var areaId: String?

    public init(
        version: Int = Self.currentVersion,
        kind: DataAreaKind,
        isDebug: Bool,
        iCloudFolderName: String,
        updatedAtMs: Int64,
        language: String? = nil,
        areaId: String? = nil,
    ) {
        self.version = version
        self.kind = kind
        self.isDebug = isDebug
        self.iCloudFolderName = iCloudFolderName
        self.updatedAtMs = updatedAtMs
        self.language = language
        self.areaId = areaId
    }

    public static func read(from url: URL) -> FileProviderActiveAreaState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FileProviderActiveAreaState.self, from: data)
    }

    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}

/// Lightweight conversation metadata entry published in `titles.json` for `FlowDownFileProvider`.
public struct FileProviderConversationTitleEntry: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    /// The title is not the conversation's: FlowDown shows its date until it is downloaded. Good for a name in the list, and
    /// for nothing that is written.
    public var isDate: Bool?
    public var creationMs: Int64
    public var modifiedMs: Int64

    public init(id: String, title: String, isDate: Bool = false, creationMs: Int64, modifiedMs: Int64) {
        self.id = id
        self.title = title
        self.isDate = isDate ? true : nil
        self.creationMs = creationMs
        self.modifiedMs = modifiedMs
    }
}

/// Lightweight title map keyed by relative path under `Conversations/`
/// (for example `"2026-12/2026-12-22/08-04-27-a1b2c3d4.fdconv"`).
public struct FileProviderTitleSnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var updatedAtMs: Int64
    public var entries: [String: FileProviderConversationTitleEntry]

    public init(
        version: Int = Self.currentVersion,
        updatedAtMs: Int64,
        entries: [String: FileProviderConversationTitleEntry],
    ) {
        self.version = version
        self.updatedAtMs = updatedAtMs
        self.entries = entries
    }

    public static func read(from url: URL) -> FileProviderTitleSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FileProviderTitleSnapshot.self, from: data)
    }

    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}

/// Cross-process Darwin notification channel used by `FlowDownFileProvider` to wake the main app after external
/// edits, renames, imports, or deletions performed in the Files app.
public enum FileProviderDarwinNotify {
    /// Posts the Darwin notification via `CFNotificationCenterGetDarwinNotifyCenter()`.
    public static func post(name: String = FileProviderBridgeContract.darwinDidChangeNotificationName) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil,
            nil,
            true,
        )
    }

    /// Registers a Darwin notification observer and unregisters cleanly on `invalidate()` or `deinit`.
    public final class Observer: @unchecked Sendable {
        /// Unique heap sentinel used as the opaque `observer` key passed to `CFNotificationCenter`.
        /// Never dereferenced inside the C callback; looked up strictly by pointer identity in `registry`.
        private final class Token {}

        private static let registry = OSAllocatedUnfairLock<[UInt: @Sendable () -> Void]>(initialState: [:])

        private let token = Token()
        private let name: String
        private let invalidated = OSAllocatedUnfairLock<Bool>(initialState: false)

        public init(
            name: String = FileProviderBridgeContract.darwinDidChangeNotificationName,
            handler: @escaping @Sendable () -> Void,
        ) {
            self.name = name
            let pointer = UnsafeRawPointer(Unmanaged.passUnretained(token).toOpaque())
            let key = UInt(bitPattern: pointer)
            Self.registry.withLock { $0[key] = handler }
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                pointer,
                { _, observer, _, _, _ in
                    guard let observer else { return }
                    let key = UInt(bitPattern: observer)
                    let callback = Observer.registry.withLock { $0[key] }
                    callback?()
                },
                name as CFString,
                nil,
                .deliverImmediately,
            )
        }

        public func invalidate() {
            let shouldRemove = invalidated.withLock { flag -> Bool in
                guard !flag else { return false }
                flag = true
                return true
            }
            guard shouldRemove else { return }
            let pointer = UnsafeRawPointer(Unmanaged.passUnretained(token).toOpaque())
            let key = UInt(bitPattern: pointer)
            Self.registry.withLock { _ = $0.removeValue(forKey: key) }
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                pointer,
                CFNotificationName(name as CFString),
                nil,
            )
        }

        deinit {
            invalidate()
        }
    }
}
