# Adding Attachments

Attachments let you add documents, screenshots, audio clips, and notes to a conversation. FlowDown processes each file on-device and sends structured context to the model together with your prompt.

## Availability

- Tap the **+** button in the composer to add a photo, a file, or a web page, or paste them. You can also drop files, pictures, text, or a folder anywhere on a chat.
- Supported formats: plain text/Markdown, PDF, common images (PNG/JPEG/WebP/HEIC), and audio (m4a/wav; other audio is transcoded automatically). FlowDown shows an error for formats it cannot read.
- Attachments work with every model. Choose a **Visual** model for images and an **Audio** model for audio clips.

## Processing Pipeline

1. **Import and archive** – Extract text, alt text, and metadata locally by file type. For PDFs, you choose between importing the text and converting the pages to images; audio is transcoded to a compact WAV.
2. **Context assembly** – Each attachment becomes a user message before your prompt:
   - Text/PDF/web: `[filename]` plus extracted text.
   - Images: visual models receive the image directly. Non-visual models receive no image; a hint under the input box asks you to switch models before sending.
   - Audio: audio-capable models receive a base64 WAV plus the description; other models use your description or note that the audio was skipped.
3. **Send to the model and tools** – FlowDown streams the prompt and attachments (including earlier turns) to the selected model; tools see the same context.

![Context menu showing Paste as Attachment on iPad mini](../../../res/screenshots/imgs/mobile-chat-context-menu-functions.png)

## Use Attachments Effectively

- Add only files relevant to the current question; large or unrelated attachments raise token costs and distract the model.
- For multi-page PDFs, mention page numbers or sections in your prompt.
- When comparing multiple files, include them in one message so they share context.
- If a reply seems off, remind the model to review the attachment section or resend with clearer instructions.

## Troubleshooting

- **Upload failed**: Usually due to limited storage or unsupported formats; convert to PDF or Markdown and retry.
- **Sync differences**: Check the sync status at the bottom of the sidebar. See [Data, Sync & Reset](/docs/documents/settings/data_backup#if-something-does-not-sync).
- **Privacy review**: Attachments leave the device only when you use cloud models, tool calls, or iCloud sync.
