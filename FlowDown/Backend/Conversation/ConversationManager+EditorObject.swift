//
//  ConversationManager+EditorObject.swift
//  FlowDown
//
//  Created by 秋星桥 on 1/31/25.
//

import Combine
import Foundation
import Storage

extension ConversationManager {
    func getRichEditorObject(identifier: Conversation.ID) -> RichEditorView.Object? {
        temporaryEditorObjects[identifier]
    }

    func setRichEditorObject(identifier: Conversation.ID, _ object: RichEditorView.Object?) {
        if let object {
            temporaryEditorObjects[identifier] = object
        } else {
            temporaryEditorObjects.removeValue(forKey: identifier)
        }
    }

    func clearRichEditorObject() {
        temporaryEditorObjects.removeAll()
    }
}

extension ConversationManager {
    static let removeAllEditorObjectsPublisher: PassthroughSubject<Void, Never> = .init()

    /// Deletes the unsent text and attachments of every conversation, including the one on screen.
    func removeAllEditorObjects() {
        clearRichEditorObject()
        Self.removeAllEditorObjectsPublisher.send(())
    }
}
