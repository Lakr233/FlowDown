import CryptoKit
import Foundation

/// A change made in Files while the data is in iCloud, written down by the extension and carried out by the app. The only
/// thing from Files that ever changes the archive.
public struct FilesRequest: Codable, Equatable, Sendable, Identifiable {
    public static let currentVersion = 1
    /// Of a request for one file (`limitToOneFile()`). An app that knows version 1 only would delete the whole conversation,
    /// so it has to pass over it.
    private static let oneFileVersion = 2
    /// Of a request operating on files inside a conversation's `files/` directory.
    private static let conversationFilesVersion = 3

    public enum Action: String, Codable, Sendable {
        case editConversation, renameConversation, deleteConversation, importConversation
        case writeConversationFile, createConversationDirectory, moveConversationFile, deleteConversationFile
        case editModel, renameModel, deleteModel, importModel
        case editSubscriptionModel, deleteSubscriptionModel, importSubscriptionModel

        public var isModel: Bool {
            switch self {
            case .editModel, .renameModel, .deleteModel, .importModel: true
            default: false
            }
        }

        public var isSubscriptionModel: Bool {
            switch self {
            case .editSubscriptionModel, .deleteSubscriptionModel, .importSubscriptionModel: true
            default: false
            }
        }

        public var isConversationFile: Bool {
            switch self {
            case .writeConversationFile, .createConversationDirectory, .moveConversationFile, .deleteConversationFile: true
            default: false
            }
        }

        public var isDelete: Bool {
            self == .deleteConversation || self == .deleteModel || self == .deleteSubscriptionModel
        }

        public var hasPayload: Bool {
            switch self {
            case .editConversation, .importConversation, .writeConversationFile,
                 .editModel, .importModel, .editSubscriptionModel, .importSubscriptionModel: true
            default: false
            }
        }
    }

    public var version = Self.currentVersion
    public var id: String
    /// Requests are carried out in this order. The time of the request, but always later than those before it.
    public var order: Int64
    /// Whose data it is for (`FilesAreaIdentity`).
    public var areaId: String
    /// When the person made the change.
    public var createdMs: Int64
    public var action: Action
    /// The path under `Conversations/`, or the model's file name.
    public var path: String
    public var conversationId: String?
    /// The new title or model name.
    public var name: String?
    /// Relative path inside `<package>/files/` for conversation-file actions.
    public var subpath: String?
    /// Destination relative path inside `<package>/files/` for `moveConversationFile`.
    public var destinationSubpath: String?
    /// Whether the payload of `writeConversationFile` is a directory (e.g. an imported folder).
    public var payloadIsDirectory: Bool?
    /// The delete is only for the file at `path`: another one has the conversation too, and that one stays. Missing in what
    /// an earlier version wrote, and then what is there when it is carried out decides.
    private var onlyThisFile: Bool?
    public var isForOneFile: Bool { onlyThisFile == true }

    public init(
        id: String = UUID().uuidString.lowercased(),
        areaId: String,
        createdMs: Int64,
        action: Action,
        path: String,
        conversationId: String? = nil,
        name: String? = nil,
        subpath: String? = nil,
        destinationSubpath: String? = nil,
        payloadIsDirectory: Bool? = nil,
    ) {
        self.id = id
        order = createdMs
        self.areaId = areaId
        self.createdMs = createdMs
        self.action = action
        self.path = path
        self.conversationId = conversationId
        self.name = name
        self.subpath = subpath
        self.destinationSubpath = destinationSubpath
        self.payloadIsDirectory = payloadIsDirectory
        version = action.isConversationFile ? Self.conversationFilesVersion : Self.currentVersion
    }

    public mutating func limitToOneFile() {
        onlyThisFile = true
        version = Self.oneFileVersion
    }

    fileprivate var isKnown: Bool {
        version == Self.currentVersion || version == Self.oneFileVersion || version == Self.conversationFilesVersion
    }

    /// What names the item, so that later requests for it wait for this one.
    public var itemKeys: Set<String> {
        let prefix = if action.isModel {
            "model:"
        } else if action.isSubscriptionModel {
            "smodel:"
        } else {
            "conversation:"
        }
        var keys: Set<String> = [prefix + path.lowercased()]
        if let conversationId { keys.insert("id:" + conversationId.lowercased()) }
        return keys
    }

    /// The id of the record the request adds to a conversation: the same each time it is carried out.
    public var entryId: String { FilesConversationChange.deterministicUUID(seed: "files-request:\(id)") }
}

/// The folder of waiting requests, `FileProviderState/requests/`. One folder each, made under a temporary name and renamed
/// into place, so it is all there or not there.
public struct FilesRequestStore: Sendable {
    private static let requestFileName = "request.json"
    private static let temporaryPrefix = ".tmp-"

    public let folderURL: URL

    public init(folderURL: URL) { self.folderURL = folderURL }

    public init(containerURL: URL) {
        self.init(folderURL: FileProviderBridgeContract.stateDirectoryURL(containerURL: containerURL)
            .appendingPathComponent("requests", isDirectory: true))
    }

    /// The requests waiting, in order. Empty when there are none, which costs one look at a folder.
    public func all() -> [FilesRequest] {
        names().compactMap { name in
            guard let data = try? Data(contentsOf: folderURL.appendingPathComponent(name).appendingPathComponent(Self.requestFileName)),
                  let request = try? JSONDecoder().decode(FilesRequest.self, from: data), request.isKnown,
                  name == Self.folderName(of: request)
            else { return nil }
            return request
        }
        .sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    }

    /// Writes a request down. `payload` puts the new contents at the URL it gets. Returns it with its place in the order.
    @discardableResult
    public func add(_ request: FilesRequest, payload: ((URL) throws -> Void)? = nil) throws -> FilesRequest {
        var request = request
        let last = names().compactMap { $0.split(separator: "-").first.flatMap { Int64($0) } }.max() ?? 0
        // The time may be the largest number there is, from the file of a model. Others still come after it.
        request.order = max(min(request.createdMs, .max / 2), ConversationTimestamp.after(last))
        let manager = FileManager.default
        let temporary = folderURL.appendingPathComponent(Self.temporaryPrefix + request.id, isDirectory: true)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: true)
        do {
            if let payload { try payload(temporary.appendingPathComponent(Self.payloadName(of: request))) }
            let file = temporary.appendingPathComponent(Self.requestFileName, isDirectory: false)
            try JSONEncoder().encode(request).write(to: file)
            let handle = try FileHandle(forUpdating: file)
            try handle.synchronize()
            try handle.close()
            try manager.moveItem(at: temporary, to: url(of: request))
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
        return request
    }

    public func payloadURL(of request: FilesRequest) -> URL {
        let isDirectory: Bool = if request.action.isModel || request.action.isSubscriptionModel {
            false
        } else if request.action == .writeConversationFile {
            request.payloadIsDirectory == true
        } else {
            true
        }
        return url(of: request).appendingPathComponent(
            Self.payloadName(of: request),
            isDirectory: isDirectory,
        )
    }

    /// Replaces what the request says, in one step.
    public func update(_ request: FilesRequest) throws {
        try JSONEncoder().encode(request).write(to: url(of: request).appendingPathComponent(Self.requestFileName), options: .atomic)
    }

    /// Hidden first, so a removal that stops half-way never leaves half a request.
    public func remove(_ request: FilesRequest) throws { try remove(named: Self.folderName(of: request)) }

    /// By the name of its folder (`names()`).
    public func remove(named name: String) throws {
        let gone = folderURL.appendingPathComponent(Self.temporaryPrefix + "done-" + name, isDirectory: true)
        try FileManager.default.moveItem(at: folderURL.appendingPathComponent(name, isDirectory: true), to: gone)
        try? FileManager.default.removeItem(at: gone)
    }

    /// Removes the requests of every other area, or all of them, with what they carry. Returns how many.
    @discardableResult
    public func removeAll(exceptFor areaId: String? = nil) -> Int {
        var count = 0
        for request in all() where areaId == nil || request.areaId != areaId {
            if (try? remove(request)) != nil { count += 1 }
        }
        if areaId == nil { try? FileManager.default.removeItem(at: folderURL) }
        return count
    }

    /// Removes what an interrupted write or removal left behind. Not what was made just now: the extension may be at it.
    public func removeLeftovers(olderThan age: TimeInterval = 3600) {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: folderURL.path)) ?? [] where name.hasPrefix(Self.temporaryPrefix) {
            let url = folderURL.appendingPathComponent(name)
            guard let made = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  made.timeIntervalSinceNow < -age
            else { continue }
            try? manager.removeItem(at: url)
        }
    }

    /// The folders of the requests, also of those this version does not know.
    public func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folderURL.path)) ?? []).filter { !$0.hasPrefix(".") }
    }

    private func url(of request: FilesRequest) -> URL { folderURL.appendingPathComponent(Self.folderName(of: request), isDirectory: true) }

    private static func folderName(of request: FilesRequest) -> String { "\(request.order)-\(request.id)" }
    private static func payloadName(of request: FilesRequest) -> String {
        if request.action.isModel { return "model.\(SmallFileKind.model.fileExtension)" }
        if request.action.isSubscriptionModel { return "subscription.\(SmallFileKind.managedModel.fileExtension)" }
        if request.action == .writeConversationFile { return "file" }
        return "conversation.\(ConversationFileFormat.packageExtension)"
    }
}
