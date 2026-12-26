# Model Vision

## Overview

FlowDown supports visual understanding through local MLX or cloud vision models. Images go straight to the selected model, which must support Vision. EXIF data is always stripped from images, and larger images are resized to ~2048 px.

## Quick Start

1. Click the **＋** in the composer, or drag/paste files into the input box.
2. On iOS/iPadOS, choose **Camera**, **Photo**, or **File**; on macOS, choose **Photo** or **File**.
3. Send your question/instruction and wait for the analysis result.

Thumbnails appear above the composer; tap one to preview it, or remove it.

![Add image from composer](../../../res/screenshots/imgs/mobile-chat-context-menu-functions.png)

## Configuration Checklist

- **Enable Vision capability**: Turn on **Visual** on the edit page of the model under **Settings → Model**. Forcing it on unsupported models will fail.

![Model capability configuration](../../../res/screenshots/imgs/ai-model-capability-configuration.png)

## How It Works

- **Vision models**: receive the image directly, plus any text stored with the attachment.
- **Text-only models**: receive no image and no recognition step runs. A hint appears under the input box while the draft holds an image, and the send button stays disabled until you switch to a Vision model or remove the image.

Images already in a conversation follow the same rule. If you switch to a text-only model later, it receives any text stored with the attachment; an image without stored text is left out of the request.

Images are always EXIF-stripped and compressed.

## Prompting & Verification

- Be explicit: “Summarize this whiteboard,” “Compare these two screenshots,” or “Convert the table to CSV.”
- Reference filenames, e.g., “In invoice.png, what is the payment due date?”
- If results look off, ask the model to re-check attachments or add more context and resend.
- Delete the message if you don’t want its images kept. Pictures and files of deleted messages are removed from your storage, too.

### Local MLX Regression Checks

With a multi-image vision checkpoint such as Qwen3.5, enable **Visual** to
exercise the local model directly:

1. Run the model verification, then start a new conversation and send a text-only message.
2. Attach one image and ask about it using an ordinary prompt. Do not insert model-specific image tokens.
3. Send a text-only follow-up about that image, then attach two images and ask the model to compare them.
4. Confirm that the image turns and text-only turns complete without a placeholder/frame-count error.

![Rendering with attachments](../../../res/screenshots/imgs/flowdown-ai-content-rendering-process.png)
