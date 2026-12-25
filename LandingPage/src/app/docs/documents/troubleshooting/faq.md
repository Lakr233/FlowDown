# FAQ

This page collects common FlowDown questions. If you still need help, see the [Issue guide](./report_issue.md) or join Discord.

## Purchase & Trials

**Is there a trial before paying?**

- Yes. Join the [Discord community](https://discord.gg/UHKMRyJcgc) or visit GitHub to get the latest TestFlight link. You can also compile the project yourself.

**Will there be future promotions or free periods?**

- The National Day 2025 free period ended on 2025-10-06. Future promotions will be announced via the in-app changelog and social channels.

> **Pricing**: We plan to make FlowDown free later this year (June 2026). As more developers join and core features mature, maintenance costs drop, so we only need to cover essentials (domain, server, docs site, developer accounts). Before going free, pricing will step down in phases. Conversations and chat features stay free; only new personalization features will require a subscription. See the [Pricing Timeline](../pricing_timeline.md) for details.

## Sync & Data

**How do I enable iCloud sync?**

- Sign in to iCloud and turn on iCloud Drive in the system settings, then turn on **Settings → Data → iCloud Sync**.
- See [Data, Sync & Reset](/docs/documents/settings/data_backup) for details.

**Why do my devices show different conversations after the update to 6.0?**

- FlowDown 6.0 does not sync with earlier versions. Update all your devices. See [Update from FlowDown 5](/docs/documents/settings/data_backup#update-from-flowdown-5).

**Can I back up or reset data?**

- FlowDown 6.0 has no database backup. You can export conversations, models, MCP servers, and chat templates one by one.
- You can reset data under **Settings → Data → Maintenance**. See [Data, Sync & Reset](/docs/documents/settings/data_backup) for steps and cautions.

## Models & Inference

**Which models are supported?**

- Apple Foundation Models (when Apple Intelligence is available).
- Any OpenAI-compatible service, such as OpenRouter.
- Local MLX models on supported Apple hardware.

**How do per-model settings apply?**

- Each model profile can set context length and custom request bodies, including `temperature`; changes affect only that profile.
- The immersive layout only changes how the UI looks; it does not affect model output.

## Tools & Automation

**How do I adjust tool availability quickly?**

- Long-press **Tools** below the composer to turn individual tools on or off.
- Full settings are under **Settings → Tools**, where you can turn **Require Confirmation** on or off.

**What automation options exist?**

- Built-in tools cover calendar planning, reminders, reading web pages, and location (iOS/iPadOS).
- MCP servers add remote tools; test connections under **Settings → Tools**.
- Apple Shortcuts provide asking models, setting default models, summarizing notes, and image-in prompts on iOS 18/macOS 15.

## Connectivity & Compliance

**Do you provide third-party credentials or tutorials?**

- No. FlowDown never distributes third-party credentials.

**Can I self-host?**

- Yes. Any OpenAI-compatible gateway works. Mind connectivity and rate limits.

## Troubleshooting

**The app reports repeated sync failures. What should I do?**

- Look at the bottom of the sidebar. It shows what is stopping the sync, such as full iCloud storage.
- Check that you are signed in to iCloud, that iCloud Drive is on, and that all your devices have FlowDown 6.0 or later.
- If the issue persists, export sanitized logs and share them with the support team.

**Where can I find diagnostic logs?**

- Go to **Settings → Support → View Logs**, choose **Share**, remove sensitive information, and attach them to your report.
