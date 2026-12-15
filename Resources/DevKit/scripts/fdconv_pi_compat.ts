// fdconv pi compatibility check.
//
// Reads every `conversation.jsonl` under a folder with pi's own session code (parseSessionEntries,
// migrateSessionEntries, buildSessionContext / buildSessionProjection from
// packages/coding-agent/src/core/session-manager.ts) and compares what pi computes with the
// `<package>.projection.json` dump FlowDown's tests write next to each package
// (FlowDownUnitTests/ConversationFile, the `fdconv` airbuild entry exports them to .airbuild/artifacts/fdconv).
//
// Usage:
//   git clone --depth 1 https://github.com/earendil-works/pi /tmp/pi-repo
//   bun Resources/DevKit/scripts/fdconv_pi_compat.ts /tmp/pi-repo <folder with .fdconv packages> [report.json]
//
// Nothing needs installing: the two runtime imports session-manager.ts pulls from outside its package are shimmed
// (`@earendil-works/pi-ai` maps to the two source files it uses, `cross-spawn` is never called).
//
// For each file it checks:
// - the first line is a version 3 session header and every other line parses;
// - pi's active path from the last line (how pi opens a file) gives the same messages as from FlowDown's leaf;
// - pi's projection with FlowDown's erased entries removed equals FlowDown's projection before tool pairing
//   (`unpairedMessages`), and the entries it comes from are the same;
// - it counts the erased entries pi would show as empty messages, and the calls FlowDown's pairing drops.
// Exit status 1 when any file differs.

import { plugin } from "bun";
import { readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const [piRoot, folder, reportPath] = process.argv.slice(2);
if (!piRoot || !folder) {
	console.error("usage: bun fdconv_pi_compat.ts <pi-repo> <folder> [report.json]");
	process.exit(2);
}

plugin({
	name: "fdconv-pi-shims",
	setup(build) {
		const transcript = JSON.stringify(join(piRoot, "packages/ai/src/utils/transcript.ts"));
		const uuid = JSON.stringify(join(piRoot, "packages/ai/src/utils/uuid.ts"));
		build.module("@earendil-works/pi-ai", () => ({
			contents: `export { getCurrentSystemMessage } from ${transcript};\nexport { uuidv7 } from ${uuid};\n`,
			loader: "ts",
		}));
		build.module("cross-spawn", () => ({
			contents: "const fail = () => { throw new Error('cross-spawn is not available in the fdconv check'); };\nexport default Object.assign(fail, { sync: fail, spawn: fail });\n",
			loader: "js",
		}));
	},
});

const pi = await import(join(piRoot, "packages/coding-agent/src/core/session-manager.ts"));

function canonical(value: unknown): string {
	if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
	if (value && typeof value === "object") {
		const keys = Object.keys(value as Record<string, unknown>).sort();
		return `{${keys.map((key) => `${JSON.stringify(key)}:${canonical((value as Record<string, unknown>)[key])}`).join(",")}}`;
	}
	return JSON.stringify(value);
}

function findFiles(root: string, name: string, found: string[] = []): string[] {
	for (const item of readdirSync(root)) {
		const path = join(root, item);
		if (statSync(path).isDirectory()) findFiles(path, name, found);
		else if (item === name) found.push(path);
	}
	return found;
}

type Projected = { sourceEntry: { id: string; fd?: { erased?: boolean } }; messages: unknown[] };
const isErased = (entry: Projected) => entry.sourceEntry.fd?.erased === true;

const results: Record<string, unknown>[] = [];
let failures = 0;
for (const file of findFiles(folder, "conversation.jsonl").sort()) {
	const packageDir = file.slice(0, -"/conversation.jsonl".length);
	const name = packageDir.slice(folder.length).replace(/^\/+/, "");
	const problems: string[] = [];
	let dump: Record<string, any>;
	try {
		dump = JSON.parse(readFileSync(`${packageDir}.projection.json`, "utf8"));
	} catch {
		results.push({ file: name, skipped: "no projection dump" });
		continue;
	}
	const content = readFileSync(file, "utf8");
	const lineCount = content.trim().split("\n").filter((line) => line.trim()).length;
	const fileEntries = pi.parseSessionEntries(content);
	pi.migrateSessionEntries(fileEntries);
	if (fileEntries.length !== lineCount) problems.push(`pi parsed ${fileEntries.length} of ${lineCount} lines`);
	const header = fileEntries[0];
	if (header?.type !== "session" || header.version !== 3) problems.push("first line is not a version 3 session header");
	const entries = fileEntries.filter((entry: { type: string }) => entry.type !== "session");

	// How pi opens the file: the last line is the leaf.
	const piContext = pi.buildSessionContext(entries);
	const fromOurLeaf = pi.buildSessionProjection(entries, dump.leafId ?? null);
	if (canonical(piContext.messages) !== canonical(fromOurLeaf.messages)) {
		problems.push("pi's context from the last line differs from the context at FlowDown's leaf");
	}
	const kept = (fromOurLeaf.entries as Projected[]).filter((entry) => !isErased(entry));
	const piMessages = kept.flatMap((entry) => entry.messages);
	if (canonical(piMessages) !== canonical(dump.unpairedMessages)) {
		const ours = dump.unpairedMessages as unknown[];
		const index = piMessages.findIndex((message, i) => canonical(message) !== canonical(ours[i]));
		problems.push(
			`messages differ (pi ${piMessages.length}, FlowDown ${ours.length}) at ${index < 0 ? Math.min(piMessages.length, ours.length) : index}:\n` +
				`  pi:       ${canonical(piMessages[index] ?? null).slice(0, 400)}\n  FlowDown: ${canonical(ours[index] ?? null).slice(0, 400)}`,
		);
	}
	const piEntryIds = kept.map((entry) => entry.sourceEntry.id);
	if (canonical(piEntryIds) !== canonical(dump.contextEntryIds)) problems.push("context entry ids differ");
	const hasCompaction = entries.some((entry: { type: string }) => entry.type === "compaction");
	if (!hasCompaction) {
		const piPath = (fromOurLeaf.entries as Projected[]).map((entry) => entry.sourceEntry.id);
		if (canonical(piPath) !== canonical(dump.pathIds)) problems.push("active path differs");
	}
	const erasedShownByPi = (fromOurLeaf.entries as Projected[]).filter(isErased).reduce((sum, entry) => sum + entry.messages.length, 0);
	if (problems.length > 0) failures += 1;
	results.push({
		file: name,
		ok: problems.length === 0,
		lines: lineCount,
		piMessages: piContext.messages.length,
		comparedMessages: piMessages.length,
		erasedEntriesPiShowsAsEmptyMessages: erasedShownByPi,
		flowdownPairingDroppedCalls: (dump.droppedToolCallIds ?? []).length,
		flowdownPairingDroppedResults: (dump.droppedToolResultIds ?? []).length,
		piModel: piContext.model,
		piThinkingLevel: piContext.thinkingLevel,
		problems,
	});
}

for (const result of results) {
	if (result.skipped) {
		console.log(`SKIP ${result.file}: ${result.skipped}`);
		continue;
	}
	console.log(
		`${result.ok ? "OK  " : "FAIL"} ${result.file}: ${result.lines} lines, pi ${result.piMessages} messages, compared ${result.comparedMessages}, ` +
			`erased shown by pi ${result.erasedEntriesPiShowsAsEmptyMessages}, FlowDown pairing drops ${result.flowdownPairingDroppedCalls}/${result.flowdownPairingDroppedResults}`,
	);
	for (const problem of result.problems as string[]) console.log(`     ${problem}`);
}
const checked = results.filter((result) => !result.skipped).length;
console.log(`fdconv pi compatibility: ${checked - failures}/${checked} files match`);
if (reportPath) writeFileSync(reportPath, `${JSON.stringify(results, null, 2)}\n`);
process.exit(failures > 0 || checked === 0 ? 1 : 0);
