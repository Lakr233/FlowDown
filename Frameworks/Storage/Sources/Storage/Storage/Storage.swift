import Foundation
@_exported import Logger
import os

public enum Storage {
    private static let DeviceIDKey = "FlowdownStorageDeviceId"
    private static let cachedDeviceId = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// Soft-deleted rows in legacy 5.x databases were physically purged after 30 days.
    package static let DeleteAfterDuration: TimeInterval = 60 * 60 * 24 * 30

    public typealias AttachmentMakeInitDataBlock = (Attachment) -> Void
    public typealias ConversationMakeInitDataBlock = (Conversation) -> Void
    public typealias MessageMakeInitDataBlock = (Message) -> Void
    public typealias ModelContextServerMakeInitDataBlock = (ModelContextServer) -> Void

    public static var deviceId: String {
        cachedDeviceId.withLock { cached in
            if let cached { return cached }
            let id = UserDefaults.standard.string(forKey: DeviceIDKey) ?? UUID().uuidString
            UserDefaults.standard.set(id, forKey: DeviceIDKey)
            cached = id
            return id
        }
    }

    #if DEBUG
        public static let databaseBaseName = "Objects+Debug"
    #else
        public static let databaseBaseName = "Objects"
    #endif
}
