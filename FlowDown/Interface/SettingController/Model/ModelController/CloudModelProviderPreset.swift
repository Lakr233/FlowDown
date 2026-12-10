//
//  CloudModelProviderPreset.swift
//  FlowDown
//

import Foundation
import Storage

struct CloudModelProviderPreset: Equatable, Sendable {
    let id: String
    let name: String
    let endpoint: String
    let responseFormat: CloudModel.ResponseFormat
    let modelListEndpoint: String

    init(
        id: String,
        name: String,
        endpoint: String,
        responseFormat: CloudModel.ResponseFormat = .chatCompletions,
        modelListEndpoint: String? = nil,
    ) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.responseFormat = responseFormat
        self.modelListEndpoint = modelListEndpoint ?? responseFormat.defaultModelListEndpoint
    }

    func makeCloudModel(deviceId: String) -> CloudModel {
        CloudModel(
            deviceId: deviceId,
            model_list_endpoint: modelListEndpoint,
            endpoint: endpoint,
            response_format: responseFormat,
        )
    }

    static let all: [CloudModelProviderPreset] = [
        .init(
            id: "openai",
            name: "OpenAI",
            endpoint: "https://api.openai.com/v1/chat/completions",
        ),
        .init(
            id: "anthropic",
            name: "Anthropic",
            endpoint: "https://api.anthropic.com/v1/chat/completions",
        ),
        .init(
            id: "google-gemini",
            name: "Google Gemini",
            endpoint: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
        ),
        .init(
            id: "xai",
            name: "xAI",
            endpoint: "https://api.x.ai/v1/chat/completions",
        ),
        .init(
            id: "deepseek",
            name: "DeepSeek",
            endpoint: "https://api.deepseek.com/v1/chat/completions",
        ),
        .init(
            id: "kimi",
            name: "Kimi",
            endpoint: "https://api.moonshot.ai/v1/chat/completions",
        ),
        .init(
            id: "minimax",
            name: "MiniMax",
            endpoint: "https://api.minimax.io/v1/chat/completions",
        ),
        .init(
            id: "glm",
            name: "GLM",
            endpoint: "https://api.z.ai/api/paas/v4/chat/completions",
        ),
        .init(
            id: "qwen",
            name: "Qwen",
            endpoint: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1/chat/completions",
        ),
        .init(
            id: "mistral-ai",
            name: "Mistral AI",
            endpoint: "https://api.mistral.ai/v1/chat/completions",
        ),
        .init(
            id: "cohere",
            name: "Cohere",
            endpoint: "https://api.cohere.ai/compatibility/v1/chat/completions",
        ),
        .init(
            id: "perplexity",
            name: "Perplexity",
            endpoint: "https://api.perplexity.ai/chat/completions",
        ),
        .init(
            id: "openrouter",
            name: "OpenRouter",
            endpoint: "https://openrouter.ai/api/v1/chat/completions",
        ),
        .init(
            id: "vercel-ai-gateway",
            name: "Vercel AI Gateway",
            endpoint: "https://ai-gateway.vercel.sh/v1/chat/completions",
        ),
        .init(
            id: "fireworks-ai",
            name: "Fireworks AI",
            endpoint: "https://api.fireworks.ai/inference/v1/chat/completions",
        ),
        .init(
            id: "together-ai",
            name: "Together AI",
            endpoint: "https://api.together.ai/v1/chat/completions",
        ),
        .init(
            id: "groq",
            name: "Groq",
            endpoint: "https://api.groq.com/openai/v1/chat/completions",
        ),
        .init(
            id: "cerebras",
            name: "Cerebras",
            endpoint: "https://api.cerebras.ai/v1/chat/completions",
        ),
        .init(
            id: "deepinfra",
            name: "DeepInfra",
            endpoint: "https://api.deepinfra.com/v1/openai/chat/completions",
        ),
        .init(
            id: "siliconflow",
            name: "SiliconFlow",
            endpoint: "https://api.siliconflow.com/v1/chat/completions",
        ),
    ]
}
