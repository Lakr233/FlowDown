import type { Metadata } from "next";
import ResourcePage from "@/components/agent-readiness/ResourcePage";

export const metadata: Metadata = {
  title: "FlowDown AI Privacy",
  description:
    "FlowDown AI privacy summary: what stays on the device, what is sent and to whom, and how to delete it.",
  alternates: {
    canonical: "/privacy",
  },
};

export default function PrivacyPage() {
  return (
    <ResourcePage
      eyebrow="Privacy"
      title="FlowDown AI Privacy"
      description="FlowDown is designed around local-first storage and user-controlled provider connections. The App Store privacy label is Data Not Collected."
      sections={[
        {
          title: "What stays with you",
          items: [
            "Conversations, models, and settings stay on the user's device. iCloud Sync is off by default. When it is on, conversations, models, MCP servers, chat templates, and details of connected accounts are also stored in the user's own iCloud.",
            "API keys and custom headers are stored in the system Keychain. If the user has iCloud Keychain, Apple syncs them to the user's other devices, whether or not iCloud Sync is on.",
            "A copy of the keys and custom headers of the user's models is also kept on the device, so that the keyboard and translation can use the models.",
            "Sign-in tokens of connected accounts are stored only in the Keychain of the device and are never synced to iCloud.",
            "Logs leave the device only if the user shares them.",
          ],
        },
        {
          title: "What is sent",
          items: [
            "When the user chooses a cloud model, messages, files, and tool results go directly from the device to that service, not through servers of ours.",
            "The keyboard, translation, and Shortcuts send recordings, text, or files to the model or service chosen for them. If it runs on the device, the content is not sent.",
            "MCP servers that are turned on are contacted when the app starts and when a message is sent.",
            "Each service handles what it receives under its own policy.",
          ],
        },
        {
          title: "Deleting data",
          body: "Erase All Data, Reset, and Delete Old Data are under Settings → Data → Maintenance. The full policy says what each of them deletes and keeps.",
        },
        {
          title: "Full policy",
          links: [
            {
              label: "Privacy policy docs",
              href: "/docs/documents/legal/privacy",
              description:
                "Full privacy policy, provider notes, and support contact details.",
            },
            {
              label: "Contact",
              href: "/contact",
              description: "Reach FlowDown support for privacy questions.",
            },
          ],
        },
      ]}
    />
  );
}
