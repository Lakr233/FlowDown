# Calendar Planning

FlowDown includes on-device calendar tools for iOS, iPadOS, and macOS. When enabled, supported models can read availability, suggest times, and create, update, or delete events in your calendar.

## Before you start

- Pick a tool-calling model (OpenRouter GPT-4o, Gemini Flash, etc.). If the current model cannot call tools, **Tools** is crossed out below the composer.
- On first use, grant Calendar permission. If you see permission errors, re-enable it in **System Settings → Privacy & Security → Calendars**.
- For iCloud calendars, sign in to the system Calendar app with the same Apple ID. The calendar data that the tools read is sent to the model you use. If you use a cloud model, it is sent to your service provider.

## Enable tools in a conversation

1. Open or start a conversation.
2. Tap **Tools** below the composer; the highlight indicates it’s on.
3. (Optional) Long-press **Tools** and check that **Calendar Tools** is on.

## Ask the model to schedule

- Use natural language: “Plan a 30-minute demo next Tuesday afternoon” or “Find a free one-hour slot next week.”
- Before the model reads or changes your calendar, FlowDown asks you and shows the details. Choose **Allow** or **Don’t Allow** each time.
- After approval, the event is saved to the default calendar, unless you named another one, and the conversation records the result.

## Troubleshooting

- **Permission denied**: reopen FlowDown after granting access, or toggle Calendar permission off/on.
- **Offline environment**: calendar tools use the local calendar database and can run offline, but cloud-dependent models may not reply without internet.
- **Repeated requests**: if responses loop, choose **Terminate** below the composer, then restate the request.
