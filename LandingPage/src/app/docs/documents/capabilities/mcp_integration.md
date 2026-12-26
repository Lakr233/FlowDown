# MCP Tools

The [Model Context Protocol (MCP)](https://modelcontextprotocol.io/introduction) connects FlowDown to external copilots, file systems, and APIs. MCP runs on FlowDown’s tool-calling pipeline, so confirmations, logging, and the **Require Confirmation** toggle behave the same as other tools.

::: warning
Only connect to MCP servers you trust—they can receive the full conversation context and attachment metadata.
:::

## Add & Configure Servers

1. Open **Settings → Tools**, then tap **+ → Create Server** (HTTP/HTTPS only).
2. Enter the **Endpoint** (usually ending with `/mcp/`) and any **Headers** (JSON map for auth/tenant tokens sent with every request). To set a display name, choose **Nickname** in the menu at the top; otherwise FlowDown shows the host name. Transport is fixed to **Streamable HTTP**.
3. Turn on **Enabled** to auto-reconnect and sync tools; turn it off to pause the server without deleting it.
4. If the server asks you to sign in, tap **Sign In**. Your sign-in stays on this device and is never synced or exported.
5. Choose **Verify Configuration** in the menu to handshake and list available tools. After verification, the list shows **Connected / Connecting / Disconnected / Connection Failed**.

Headers are stored in the system Keychain. If you use iCloud Keychain, Apple syncs them to your other devices. The list shows “Headers are not on this device yet.” until they arrive.

## Import / Export

- Export with **Export Server** in the menu of the server page or from the row context menu. FlowDown creates a `.fdmcp` file you can keep or share. The file contains the server's headers, so remove credentials before you share it.
- Import via **+ → Import from File**, by dragging a `.fdmcp` into the list, or by opening a `.fdmcp` file/URL in FlowDown (for example from Files or AirDrop).

## Using MCP Tools in a Conversation

- Enabled servers reconnect automatically during conversation prep; their tools are appended when the chosen model supports tool calls.
- When a model requests an MCP tool, FlowDown asks you first and shows the model's reason. Turn off **Require Confirmation** under **Settings → Tools** to run tools without asking.
- Choose **Allow** to run the tool. Results appear in the **Trace** of the reply: text is inlined, and image/audio outputs are attached so you and the model can inspect them. Errors are logged.
- The status in MCP settings reflects the live connection; re-run **Verify Configuration** if a server looks stuck.

### Example scenarios

- “List the files in my project” → file-system MCP server.
- “Summarize the latest pull requests” → GitHub MCP server.
- “Send an email to the team” → mail MCP server.

## Supported Transports

- **HTTP / HTTPS** streaming only. App sandboxing blocks stdio transports, and SSE support is deprecated, so neither is available.

## Best Practices

- Review the server’s privacy scope and credentials before enabling; keep secrets in headers minimal and rotate them regularly.
- Disable servers when not needed to avoid background reconnections.
- Audit tool calls from **Settings → Support → View Logs** and keep only the servers required for current conversations.

## Advanced: edit `.fdmcp` manually

You can export a `.fdmcp` file, edit a few fields, and re-import:

- `name`: custom nickname; if blank, FlowDown falls back to the host name.
- `timeout`: request timeout in seconds (integer).

After editing, import via **Settings → Tools → + → Import from File** or open the file directly in FlowDown, then run **Verify Configuration** to validate.
