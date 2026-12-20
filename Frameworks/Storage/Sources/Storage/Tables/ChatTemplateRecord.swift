import Foundation

public final class ChatTemplateRecord: Identifiable, Codable, Equatable, Hashable, TableNamed, Updatable {
    public typealias ID = String
    public static let tableName: String = "ChatTemplate"
    public var id: String { objectId }

    public package(set) var objectId: String = UUID().uuidString
    public package(set) var deviceId: String = Storage.deviceId
    public package(set) var name: String = ""
    public package(set) var avatar: Data = .init()
    public package(set) var prompt: String = ""
    public package(set) var inheritApplicationPrompt: Bool = true
    public package(set) var sortIndex: Double = 0
    public package(set) var creation: Date = .now
    public package(set) var modified: Date = .now
    public package(set) var removed: Bool = false

    public enum CodingKeys: String, CodingKey {
        case objectId, deviceId, name, avatar, prompt, inheritApplicationPrompt, sortIndex, creation, modified, removed
    }

    public init(
        deviceId: String,
        objectId: String = UUID().uuidString,
        name: String = "",
        avatar: Data = .init(),
        prompt: String = "",
        inheritApplicationPrompt: Bool = true,
        sortIndex: Double = 0,
        creation: Date = .now,
    ) {
        self.deviceId = deviceId
        self.objectId = objectId
        self.name = name
        self.avatar = avatar
        self.prompt = prompt
        self.inheritApplicationPrompt = inheritApplicationPrompt
        self.sortIndex = sortIndex
        self.creation = creation
        modified = creation
    }

    public func markModified(_ date: Date = .now) { modified = date }

    public static func == (lhs: ChatTemplateRecord, rhs: ChatTemplateRecord) -> Bool {
        lhs.objectId == rhs.objectId && lhs.deviceId == rhs.deviceId && lhs.name == rhs.name &&
            lhs.avatar == rhs.avatar && lhs.prompt == rhs.prompt &&
            lhs.inheritApplicationPrompt == rhs.inheritApplicationPrompt &&
            lhs.sortIndex == rhs.sortIndex && lhs.creation == rhs.creation &&
            lhs.modified == rhs.modified && lhs.removed == rhs.removed
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combineAll(objectId, deviceId, name, avatar, prompt, inheritApplicationPrompt, sortIndex, creation, modified, removed)
    }
}
