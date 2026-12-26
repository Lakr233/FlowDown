# Tools & Automation

Tool-capable models can use built-in tools and MCP extensions to enrich context or take actions. Turn off **Require Confirmation** only when you fully trust the model and endpoint.

## Built-in tools

| Group              | What it does                                                                                |
| ------------------ | ------------------------------------------------------------------------------------------- |
| Calendar           | Read availability, suggest times, create/update/delete events.                              |
| Reminders          | View, create, update, and delete reminders.                                                 |
| Web Reader         | Fetch pages and return their content.                                                       |
| Location           | Current coordinates and address (iOS/iPadOS).                                               |
| Advanced Features  | Let the model read and write app data. Off by default.                                      |
| MCP                | Connect external MCP servers to extend tools — see [MCP Integration](./mcp_integration.md). |

## How to enable

- In conversation: use the **Tools** toggle below the composer when the model supports tool calls; long-press it to turn individual built-ins and MCP servers on or off.
- Global: under **Settings → Tools**, manage built-ins and MCP servers; turn off **Require Confirmation** only if you need full automation.

## Run flow

1. The model emits a function name with JSON args (including dynamic MCP tools).
2. You confirm, then it runs. With **Require Confirmation** off, it runs immediately. Reading web pages never asks.
3. Results are written into the conversation and shown in the **Trace** of the reply; chaining is supported.

## Multimodal & attachments

- Supports text/Markdown, PDF, common images, audio (auto-transcoded to WAV); import via the + button, drag-and-drop, or paste.
- Media returns only when the model declares matching capabilities; very large attachments can slow sync.

For scenarios: calendar flow in [Calendar Workflow](../guides/calendar_workflow.md), attachments in [Attachments](./attachments.md), and shortcuts in [Apple Shortcuts](../guides/apple_shortcuts.md).
