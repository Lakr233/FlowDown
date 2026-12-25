# Chat Flow

When you press **Send**, FlowDown coordinates system prompts, attachments, tool calls, and model reasoning to complete a conversation. Understanding this flow helps you debug prompts, optimize settings, and find performance bottlenecks.

## 1. Composition & Validation

1. **Merge context**: Combine your draft with history. Existing system prompts, past user/assistant messages, and attachments stored with the conversation are converted into this request.
2. **Capability check**: Verify the current model supports the needed abilities (vision, tool calling, auxiliary tasks). If not, FlowDown will suggest switching models or adjusting settings.
3. **Inject dynamic instructions**:
   - Runtime info (model name, current time, locale).
4. **Append user input** after the latest system instructions so the model can read your final intent.

## 2. Pre-Actions

Before contacting the model, FlowDown performs lightweight tasks to prepare context:

- **Attachment extraction** – Uses the text of PDFs and text files. Images go straight to vision models; no separate recognition step runs.
- **Template recall** – Existing system prompts (including templates) are inherited from history.
- **Tool environment setup** – Gathers enabled tools; if MCP servers are enabled, connections are warmed up.

**Note**: The above steps run locally, except that FlowDown connects to the MCP servers you enabled.

## 3. Execution Loop

With the state ready, FlowDown enters an interactive loop with the selected model:

1. **Persist data** – Save the user message and attachments to the conversation's file. If FlowDown quits while a reply is being written, the part already received is kept.
2. **Trim context** – Estimate tokens for the full request (including tool definitions). If over the limit, remove the oldest non-system messages first and indicate that trimming occurred.
3. **Send prompt** – Stream the prepared messages plus tool definitions.
4. **Monitor output** – Show reasoning traces, collect tool-call requests, and accept model-generated images.
5. **Handle tool calls** – Validate and run tools. Tools may return images or audio (audio is transcoded). Very long text is truncated at 64k before returning to the model.
6. **Continue** – The model can keep reasoning or trigger more tools until no pending calls remain.

You can stop at any time with the stop button. Long-press **Tools** below the composer to turn individual tools on or off.

## 4. Response Assembly

- Combine final text, code blocks, inline images, and tool outputs into the renderer.
- Clean up formatting (Markdown rendering, code beautification, LaTeX highlighting).
- Show the reasoning and each tool call in the chat while the model replies if **Settings → General → Show Thinking and Tool Calls** is on.

## 5. Persistence & Sync

- Messages, attachments (including tool-produced media), and tool outputs are written to the conversation's own file.
- If iCloud Sync is on, the file syncs through iCloud Drive; otherwise it stays on the device. If two devices change the same conversation, both sets of changes are merged.
- **Retry** and **Redo (Edit)** keep the earlier version with everything below it. Use **View previous versions** below the reply to open it again.

## 6. Auxiliary Tasks

- If auto-rename is enabled, the chat model refreshes conversation titles and icons.
- Diagnostic logs are recorded for export via **Settings → Support → View Logs**.

You can view details at any time: in the message menu, choose **View Raw** to see the unformatted text of a message. Tap the activity line above a reply to open the **Trace** with its reasoning and tool calls.
