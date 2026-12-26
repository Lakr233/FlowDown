import Foundation
import os

/// The `[Sync]` lines of the log. A person sends the logs of two devices, and these lines are laid side by side: the same
/// record, marker or size in both says that it is the same change, and the times at their start say how long it took.
///
/// Ids, counts, sizes, times, states and error codes only: no title, no text, no address, and no name of a file, a folder
/// or a device that a person chose.
public enum SyncLog {
    /// More of a kind in one go are only counted: a first sync has thousands.
    public static let namedLimit = 10

    public static func info(_ text: String) { Logger.syncEngine.infoFile("[Sync] \(text)") }
    public static func error(_ text: String) { Logger.syncEngine.errorFile("[Sync] \(text)") }

    /// Each of `lines`, or how many they are.
    public static func info(each lines: [String], otherwise count: (Int) -> String) {
        guard lines.count <= namedLimit else { return info(count(lines.count)) }
        lines.forEach(info)
    }

    // MARK: Values

    /// This installation, the first 8 characters of `Storage.deviceId`.
    public static var device: String { Storage.deviceId.prefix(8).lowercased() }

    /// UTC to the millisecond, as at the start of a line. A marker may say no time (`Int64.max`).
    public static func time(_ milliseconds: Int64?) -> String {
        guard let milliseconds, milliseconds != .max else { return "none" }
        return ConversationTimestamp.string(milliseconds: milliseconds)
    }

    /// A record: the first 8 characters of its id, and its time.
    public static func record(_ line: ConversationLine?) -> String {
        guard let line, let id = line.id else { return "none" }
        return "\(name(id))@\(time(line.timestampMilliseconds))"
    }

    /// The first 8 characters of an id. A row without a conversation's id (`fdconv-pending:<path>` and the like) is its package.
    public static func name(_ id: String) -> String {
        guard id.contains(":"), id.hasPrefix("fdconv-") else { return String(id.prefix(8)) }
        return package(ConversationIndex.packagePath(ofRowId: id))
    }

    /// A whole id, as the lines without `[Sync]` say it. A row without one is its package, as in `name`.
    public static func id(_ id: String) -> String { id.hasPrefix("fdconv-") ? name(id) : id }

    /// The path of a package below `Conversations/`. A folder or package a person named is a short hash of its name, the same
    /// on every device.
    public static func package(_ relativePath: String) -> String {
        relativePath.split(separator: "/").map { part in
            let suffix = "." + ConversationFileFormat.packageExtension
            guard part.hasSuffix(suffix) else {
                return part.allSatisfy { $0.isNumber || $0 == "-" } ? String(part) : "named-" + hash(part)
            }
            let name = String(part.dropLast(suffix.count))
            return (ConversationPackage.isAppGivenName(name) ? name : "named-" + hash(name)) + suffix
        }.joined(separator: "/")
    }

    /// The package itself, without the folders it is in.
    public static func package(_ url: URL) -> String { package(url.lastPathComponent) }

    /// The name of an attachment's file, made from its content (`ConversationAttachmentFile`); any other is not told.
    public static func attachment(_ name: String) -> String {
        let stem = name.prefix { $0 != "." }
        return isContentHash(stem) ? String(name.prefix(8)) : "named-" + hash(name)
    }

    /// The path of any file or folder. What the app named, a folder of its own or a file called by an id or the hash of its
    /// content, is told; any other name is a short hash as in `package`.
    public static func file(_ path: String) -> String {
        path.split(separator: "/").map { part in
            let part = String(part), stem = (part as NSString).deletingPathExtension, suffix = (part as NSString).pathExtension
            if ownNames.contains(part) || UUID(uuidString: stem) != nil || isContentHash(stem) { return part }
            return ownSuffixes.contains(suffix) ? "named-" + hash(stem) + "." + suffix : package(part)
        }.joined(separator: "/")
    }

    private static let ownNames: Set<String> = [
        DataAreaLayout.conversations, DataAreaLayout.deleted, DataAreaLayout.models, DataAreaLayout.mcp, DataAreaLayout.templates,
        DataAreaLayout.managedModels, ConversationFileFormat.jsonlFileName,
    ]
    private static let ownSuffixes: Set<String> = Set(SmallFileKind.allCases.map(\.fileExtension) + [LocalModel.packageExtension, "json"])

    private static func isContentHash(_ stem: some StringProtocol) -> Bool { stem.count == 64 && stem.allSatisfy(\.isHexDigit) }

    private static func hash(_ name: some StringProtocol) -> String {
        String(ConversationAttachmentFile.sha256Hex(Data(name.precomposedStringWithCanonicalMapping.utf8)).prefix(8))
    }

    // MARK: Lines

    static func started(area: any DataArea, environment: DataAreaEnvironment, was previous: DataAreaState?) {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if targetEnvironment(macCatalyst) || os(macOS)
            let system = "mac"
        #else
            let system = "ios"
        #endif
        func value(_ key: String) -> String { Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "none" }
        func account(_ identity: String) -> String {
            identity.hasPrefix("icloud-") ? String(identity.dropFirst("icloud-".count).prefix(8)) : identity
        }
        func answer(_ isTrue: Bool) -> String { isTrue ? "yes" : "no" }
        info(
            "start device=\(device) app=\(value("CFBundleShortVersionString"))(\(value("CFBundleVersion"))) "
                + "os=\(system)-\(version.majorVersion).\(version.minorVersion).\(version.patchVersion) "
                + "area=\(area.kind.rawValue)\(area.access.isReadOnly ? "(read-only)" : "") account=\(account(area.identity)) "
                + "sync=\(environment.syncEnabled ? "on" : "off") container=\(answer(environment.ubiquityContainer != nil)) "
                + "token=\(answer(environment.ubiquityIdentityToken != nil))"
                + (previous.map { " was=\(account($0.identity))" } ?? ""),
        )
    }

    /// A conversation deleted on this device: another one says the same `deletedAt` when it follows.
    static func deleted(_ conversationId: String, deletedAt: Int64, isWritten: Bool) {
        info("deleted \(conversationId) here deletedAt=\(time(deletedAt)) device=\(device)\(isWritten ? "" : " (a later delete is there already)")")
    }
}
