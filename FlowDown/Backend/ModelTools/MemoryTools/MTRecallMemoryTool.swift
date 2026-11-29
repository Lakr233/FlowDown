//
//  MTRecallMemoryTool.swift
//  FlowDown
//
//  Created by Alan Ye on 8/14/25.
//

import ChatClientKit
import Foundation

final class MTRecallMemoryTool: MemoryModelTool, @unchecked Sendable {
    var interfaceName: String {
        String(localized: "Recall Memory")
    }

    var interfaceIcon: String {
        "square.and.arrow.up"
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "recall_memory",
            description: "Retrieve every stored memory for context about the user's preferences, projects and history.",
            parameters: [
                "type": "object",
                "properties": [:],
                "additionalProperties": false,
            ],
            strict: true,
        )
    }

    func execute(_: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        await ModelToolOutput(text: MemoryStore.shared.recallToolText())
    }
}
