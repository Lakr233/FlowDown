# Inference Configuration

One place for context windows, sampling, and Reasoning/Thinking toggles. Settings apply per model profile and take effect immediately. With iCloud Sync on, the settings of cloud models sync to your other devices.

For local, on-device inference, FlowDown supports MLX model profiles only. GGUF and Core ML files are not supported as direct local model formats in the app. You can download MLX models from Hugging Face or ModelScope under **Settings → Model → ＋ → Download Model**. An interrupted download can continue where it stopped.

Current local model families include:

- Llama, Mistral, Mixtral, and Mistral 3
- Phi, Phi-3, and PhiMoE
- Gemma, Gemma 2, Gemma 3, Gemma 3n, and Gemma 4
- Qwen 2, Qwen 3, Qwen 3 MoE, Qwen 3 Next, Qwen 3.5, and Qwen 3.5 MoE
- DeepSeek V2 and V3
- GLM-4 and GLM-4 MoE
- Granite and Granite MoE Hybrid
- LFM2 and LFM2 MoE
- OLMo 2, OLMo 3, and OLMoE
- MiMo and MiMo V2 Flash
- MiniCPM, Cohere, InternLM 2, OpenELM, and StarCoder 2
- Falcon H1, BitNet, SmolLM 3, ERNIE 4.5, and EXAONE 4
- Baichuan M1, Bailing MoE, AfMoE, and MiniMax
- GPT-OSS, Jamba, Mamba 2, Apertus, and Hunyuan
- AceReason, Nanbeige, NanoChat, Nemotron H, Nemotron Labs Diffusion, and Lille 130M

Support follows the model's MLX `model_type`; individual checkpoints can still require compatible tokenizer or prompt metadata.

## Where to edit

1. Go to **Settings → Model** and pick a profile.
2. Adjust items under **Parameters** and **Networking (Advanced)**, then save.

## Core parameters

- **Context Length**: how much history and attachments a model can keep. If the estimate exceeds the limit, FlowDown trims the oldest non-system messages; if nothing can be trimmed, the request is cancelled. Presets: 4k/8k/16k/32k/64k/100k/200k/1M/Infinity.
- **Sampling keys**: add `temperature`, `top_p`, `top_k`, `presence_penalty`, `frequency_penalty`, or `repetition_penalty` in JSON/editor view. Change one knob at a time with small steps. FlowDown sends no `temperature` unless you set one here, so the provider's default applies.

## Advanced reasoning (Reasoning / Thinking)

For providers that support chain-of-thought keys in the request body:

1. Open **Body Fields** and choose **Reasoning** in the menu.
2. Pick a **Parameter Format**: `reasoning` / `reasoning_effort` / `thinking` / `enable_thinking` / `thinking_mode`.
3. Pick an **Effort** or a **Budget** preset (512/1024/4096/8192 tokens). For a budget, FlowDown writes `reasoning.max_tokens`, `thinking.budget_tokens`, or `thinking_budget` based on the format.
4. Add provider-specific switches or tracing fields in the same JSON object if needed.

> The menu keeps one reasoning format. Picking another one replaces the keys that are there.

## Context and tools

- Counted toward context: global/per-conversation system prompts, recent messages, attachment text/media, tool definitions and outputs, reasoning fields.
- Media estimates: images ~512 tokens; audio ~1024 tokens. When trimmed, FlowDown shows “Some messages have been removed to fit the model context length.”
- Control usage: lower MCP result counts or compress long chats.

## Provider & networking options

- **Headers / Body**: set auth, tenant IDs, reasoning toggles, or sampling keys in **Header** and **Body Fields**. Keep JSON valid.
- **Content format**: `chatCompletions` vs `responses` must match the endpoint, or calls will fail.
- **Capabilities**: declare **Tool**, **Visual**, **Audio**, and **Role** (developer role) to expose the right UI toggles and control attachment return paths.

## Related links

- For endpoint, header/body layout, see [Cloud Models Setup](./cloud_models_setup.md#advanced-custom-enterprise-setup).
- For conversation compression or prompt hygiene, see [System Prompts](../configuration/system_prompts.md).
