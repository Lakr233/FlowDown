import type { Metadata } from "next";
import ResourcePage from "@/components/agent-readiness/ResourcePage";

export const metadata: Metadata = {
  title: "FlowDown AI Privacy",
  description:
    "FlowDown AI privacy summary, local-first storage model, provider data flow, and iCloud Sync notes.",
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
          title: "Data handling",
          items: [
            "Content and configurations stay on the user's device unless the user turns on iCloud Sync or sends content to a model service or tool.",
            "iCloud Sync is off by default. When it is on, conversations with their images and files, model and MCP server settings, and chat templates are stored in the user's own iCloud.",
            "API keys are entered by the user and stored in the system Keychain. If the user has iCloud Keychain, Apple syncs them to the user's other devices, whether or not iCloud Sync is on.",
            "In FlowDown 5 and earlier, API keys are saved with the model on the user's device and, if iCloud sync is on, in the user's own iCloud.",
            "MCP server headers are configured by the user inside FlowDown.",
            "Logs can be exported by the user for support after sensitive data is removed.",
          ],
        },
        {
          title: "External providers",
          body: "When a user chooses cloud models, MCP tools, or iCloud sync, data may be sent to the selected provider or Apple service according to that provider's policy. Users control which providers and tools are enabled.",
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
