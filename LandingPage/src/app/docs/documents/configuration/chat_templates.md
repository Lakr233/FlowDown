# Chat Templates

Chat templates seed new conversations with consistent system prompts and a recognizable emoji avatar. Each template stores its name, emoji, system prompt, and whether it inherits the app-level prompt. Templates do not capture tool selections, starter messages, or inference preferences.

## Create or Import

- **Generate from an active conversation**: Open the conversation menu and choose **Generate Chat Template**. FlowDown uses the current chat model to extract a name, emoji, and prompt from recent exchanges (needs at least one user and one assistant message) and saves it to **Settings → General → Chat Template**. The model must support tool calls.
- **Create from scratch**: Go to **Settings → General → Chat Template** and tap **＋ → Create Template** to start with a blank template.
- **Rewrite an existing template**: In the template editor, tap the sparkle button to have the default chat model rewrite the prompt based on your instructions.
- **Import**: In the template list, choose **＋ → Import from File** to load `.fdtemplate` files (supports multi-select). You can also drag and drop `.fdtemplate` files into the list or open them from Finder/Share to import; templates with the same identifier are replaced.

![Chat template quick actions](../../../res/screenshots/imgs/chat-template-management-interface.png)

![AI rewrite workflow](../../../res/screenshots/imgs/ai-assisted-template-rewriting-flow.png)

## Edit and Manage

- Inside a template, change the emoji avatar, name, prompt, and whether it inherits the app-level prompt. Save with the checkmark.
- Use **Create Copy** to duplicate a template, **Export Template** to share a `.fdtemplate`, and **Delete Template** to remove it. Each template is its own file and is synced when iCloud Sync is on. Templates can be reordered by dragging in the list; swipe or context menus also delete entries.

![Template configuration and lifecycle](../../../res/screenshots/imgs/template-configuration-and-lifecycle-management-interface.png)

## Use Templates

- Tap **＋** in the sidebar and pick a template under **New Chat with Template**. On macOS, the File menu also offers **New Chat with Template**.
- Applying a template sets the conversation icon and name, writes the template prompt as a system message, and—if **Application Prompt Behavior** is set to **Ignore**—first clears the default system prompt and notes which template supplied it.

## Tips

- Keep prompts concise so they stay reusable across models.
- Pair templates with [Inference Configuration](../models/inference_configuration.md) to pre-allocate reasoning budgets when needed.
