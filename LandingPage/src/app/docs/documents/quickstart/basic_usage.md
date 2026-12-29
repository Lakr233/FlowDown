# Basic Usage

FlowDown provides an immersive chat interface, supports local models, and can sync data through your iCloud. This guide combines the first-chat steps with everyday usage.

## Start your first conversation

1. Open FlowDown and click **＋** in the sidebar; the composer appears at the bottom.
2. Choose a model below the composer: Apple Intelligence, a local MLX model, or a cloud profile you configured. To download a local model from Hugging Face or ModelScope, go to **Settings → Model** and choose **＋ → Download Model**.
3. Below the composer, toggle **Tools** (calendar/reminders/web pages/MCP) as needed.
4. Type your message. `Shift + Enter` adds a new line. Drag files to attach text/Markdown, PDF, PNG/JPEG/WebP/HEIC, or audio (m4a/wav; others auto-transcoded).
5. Press `Enter` (or tap send) to send. Stop a reply with **Terminate** below the composer or in the conversation menu.

## Manage conversations

- The list on the left shows all conversations. Click to switch; on touch devices you can swipe, and right-click/long-press to open the quick menu.
- The assistant auto-generates a title and icon after the first reply. Use the quick menu to choose **Rename** or **Pick New Icon**.
- Use **Duplicate** to create a copy of a conversation.
- Use **Export Conversation File** to save a conversation as a file, and open the file in FlowDown to add it again, also on another device.
- To turn individual tools on or off, long-press **Tools** below the composer.

![Conversation quick menu](../../../res/screenshots/imgs/conversation-set-new-icon.png)

## UI & rendering

- Replies support full Markdown (tables, code blocks, quotes).
- In the message menu, **View Raw** shows the unformatted text of a message; you can also copy, share, edit, or delete it here.
- **Retry** and **Redo (Edit)** keep the earlier version with everything below it. Choose **View previous versions** to open it again.
- Files the model writes appear below its answer. Click one to open it.

## Cross-device sync

FlowDown stores data on your device and can optionally sync it through iCloud Drive.

- Turn on **Settings → Data → iCloud Sync** on each device. The bottom of the sidebar shows what is syncing, or what is stopping it.
- If two devices change the same conversation, both sets of changes are merged.
- All devices need FlowDown 6.0 or later. See [Data, Sync & Reset](/docs/documents/settings/data_backup) for updating from FlowDown 5 and for exporting your data.

## Mac shortcuts

| Command         | Shortcut |
| --------------- | -------- |
| Duplicate       | ⌘D       |
| Export Markdown | ⇧⌘E      |
| Rename          | ⇧⌘R      |
| Favorite        | ⇧⌘S      |
| Retry           | ⌘R       |
| Terminate       | ⌘.       |
| Focus Input     | ⌘L       |
| Toggle Tools    | ⌘T       |

## Next steps

- Use built-in tools: see [Tools](../capabilities/tools_automation.md).
- Explore scenarios such as [Calendar Workflow](../guides/calendar_workflow.md).
- Tune inference and models in [Cloud Models Setup](../models/cloud_models_setup.md) and [Inference Configuration](../models/inference_configuration.md).
