# Configure Cloud Models

FlowDown supports any OpenAI-compatible HTTPS service using either chat completions or responses.

## Create or import a model

1. Open **Settings → Model**.
1. Tap the **＋** in the top-right corner.
1. Under **Cloud Model**, choose **External Provider** to start with the endpoint of a known provider, or **Empty Model** to start from scratch.
1. To reuse saved profiles, select **Import Model → Import from File** and load an exported `.fdmodel` or `.plist`.

## Connect your provider

1. Create a blank profile or open an existing one.
1. Enter the full inference URL (for example, `https://api.example.com/v1/chat/completions` or `/v1/responses`). FlowDown auto-detects and sets **Content Format**; switch it manually if detection is wrong.
1. Set the model identifier. Tap the field to **Select from Server**, which calls the model list endpoint (defaults to `$INFERENCE_ENDPOINT$/../../models`; to use a different path, edit `model_list_endpoint` in an exported file).
1. Enter the **Authorization** token, which is sent as `Authorization: Bearer <token>`, and add any required custom headers. Custom headers can override Authorization for other authentication schemes. Tokens and headers are stored in the system Keychain.
1. Add JSON in **Body Fields**. The menu inserts reasoning options, sampling parameters, input/output modalities, or provider flags.
1. Toggle capabilities (**Tool**, **Visual**, **Audio**, and **Role** for the developer role), set context length and nickname, then save.

> Tip: In the editor, `⋯` lets you **Verify Model** (connectivity), **Duplicate**, or **Export Model** to keep a copy.

## Best practices

- **Endpoint & format**: keep the inference URL aligned with **Content Format** (chat completions vs responses) to avoid HTTP errors.
- **Model list**: use **Select from Server** instead of typing IDs.
- **Body fields**: add provider-specific keys (reasoning budgets, `top_p` / `top_k`, modalities, etc.) via **Body Fields**, ensuring valid JSON.
- **Copies**: model settings sync when iCloud Sync is on. Before major edits, use **Export Model** to keep a copy. The file contains your API key and headers, so remove them before you share it.

<a id="advanced-custom-enterprise-setup"></a>

## Advanced: Custom / Enterprise Setup

For private deployments or bespoke gateways. Connect only trusted endpoints—misconfigurations can leak data or incur costs.

- **Create**: **Settings → Model → ＋ → Cloud Model → Empty Model**. Edit inline or export `.fdmodel`, tweak externally, then re-import.
- **Key fields** (unused fields can be empty strings/collections):

  | Key                                             | Purpose                                                                                                         |
  | ----------------------------------------------- | --------------------------------------------------------------------------------------------------------------- |
  | `endpoint`                                      | Inference URL such as `/v1/chat/completions` or `/v1/responses`; must match `response_format`.                  |
  | `response_format`                               | `chatCompletions` or `responses`, aligned with the endpoint.                                                    |
  | `model_identifier`                              | Model name sent to the provider.                                                                                |
  | `model_list_endpoint`                           | List endpoint (defaults to `$INFERENCE_ENDPOINT$/../../models`) for **Select from Server**.                     |
  | `token` / `headers`                             | Auth info; custom headers can override the default `Authorization: Bearer ...`.                                 |
  | `body_fields`                                   | JSON string merged into the request body—use it for reasoning toggles, budgets, sampling keys, modalities, etc. |
  | `capabilities` / `context` / `name` / `comment` | Declare capabilities, context window, display name, and notes to drive UI toggles and trimming.                 |

- **Verify & audit**: after saving, run `⋯ → Verify Model`; audit calls in **Settings → Support → View Logs**. Remove/disable unused configs to avoid accidental calls.
