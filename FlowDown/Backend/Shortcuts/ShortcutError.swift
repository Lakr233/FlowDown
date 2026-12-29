import Foundation

enum ShortcutError: LocalizedError {
    case emptyMessage
    case modelUnavailable
    case emptyResponse
    case imageNotAllowed
    case imageNotSupportedByModel
    case invalidImage
    case audioNotAllowed
    case audioNotSupportedByModel
    case invalidAudio
    case invalidCandidates
    case toolCallNotSupportedByModel
    case appNotReady
    case templateUnavailable
    case invalidFields
    case invalidAttachment
    case inferenceFailed(String)
    case transcriptionFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyMessage: String(localized: "Empty message.")
        case .modelUnavailable: String(localized: "Unable to find the selected model.")
        case .emptyResponse: String(localized: "The model did not return any content.")
        case .imageNotAllowed: String(localized: "This shortcut does not accept images.")
        case .imageNotSupportedByModel: String(localized: "The selected model does not support image inputs.")
        case .invalidImage: String(localized: "The provided image could not be processed.")
        case .audioNotAllowed: String(localized: "This shortcut does not accept audio.")
        case .audioNotSupportedByModel: String(localized: "The selected model does not support audio inputs.")
        case .invalidAudio: String(localized: "The provided audio could not be processed.")
        case .invalidCandidates: String(localized: "At least one candidate is required.")
        case .toolCallNotSupportedByModel: String(localized: "This model does not support tool call or no model is selected.")
        case .appNotReady: String(localized: "FlowDown is not ready yet. Please open the app and try again.")
        case .templateUnavailable: String(localized: "Unable to find the selected chat template.")
        case .invalidFields: String(localized: "At least one field name is required.")
        case .invalidAttachment: String(localized: "One or more provided files could not be read as text.")
        case let .inferenceFailed(message): message
        case let .transcriptionFailed(message): message
        }
    }
}

enum ShortcutUtilitiesError: LocalizedError {
    case unableToCreateURL
    case invalidMessageEncoding
    case conversationNotFound
    case conversationHasNoMessages
    case conversationHasNoReplies

    var errorDescription: String? {
        switch self {
        case .unableToCreateURL: String(localized: "Unable to construct URL.")
        case .invalidMessageEncoding: String(localized: "Unable to encode the provided message.")
        case .conversationNotFound: String(localized: "No conversations were found.")
        case .conversationHasNoMessages: String(localized: "The latest conversation does not contain any messages.")
        case .conversationHasNoReplies: String(localized: "This conversation does not have any assistant replies yet.")
        }
    }
}
