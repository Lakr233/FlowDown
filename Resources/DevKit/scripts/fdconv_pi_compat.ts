// fdconv pi compatibility check.
//
// Reads every `conversation.jsonl` under a folder with pi's own session code (parseSessionEntries,
// migrateSessionEntries, buildSessionContext / buildSessionProjection from
// packages/coding-agent/src/core/session-manager.ts) and compares what pi computes with the
// `<package>.projection.json` dump FlowDown's tests write next to each package
// (FlowDownUnitTests/ConversationFile, the `fdconv` airbuild entry exports them to .airbuild/artifacts/fdconv).
//
// Usage:
//   git clone https://github.com/earendil-works/pi /tmp/pi-repo && git -C /tmp/pi-repo checkout 1b90f0ea608bd989628467b7f00320e58948ba4d
//   (the pi commit the check was written and last run against; a newer pi may change what it computes)
//   bun Resources/DevKit/scripts/fdconv_pi_compat.ts /tmp/pi-repo <folder with .fdconv packages> [report.json]
//
// Nothing needs installing: the two runtime imports session-manager.ts pulls from outside its package are shimmed
// (`@earendil-works/pi-ai` maps to the two source files it uses, `cross-spawn` is never called).
//
// For each file it checks:
// - the first line is a version 3 session header and every other line parses;
// - whether pi's path from the last line (how pi opens a file) is FlowDown's active path, both as entry ids with erased
//   and side entries (session_info, label, flowdown.meta) left out: the comparison FlowDown's tests make
//   (`FDConv.piLastLinePath`, `livePath`), so records without messages count the same on both sides. It need not be:
//   the last line can be off FlowDown's branch (the latest retry deleted, or a file appended to without sorting). Such
//   files are counted, and the answer must match the dump's `piLastLineOnActiveBranch` (what FlowDown expects of pi; a
//   dump without it expects the same branch). The ids themselves must match the dump's `piLastLinePathIds` and
//   `livePathIds` when it has them;
// - pi's projection with FlowDown's erased entries removed equals FlowDown's projection before tool pairing
//   (`unpairedMessages`), and the entries it comes from are the same. FlowDown's compaction rules are applied to pi's
//   side first, and counted: a compaction without a system message (none, or one whose role is not "system"), or whose
//   firstKeptEntryId names a tool result on the compaction's own path, is not applied (FlowDown never writes one; pi
//   would apply it), and an empty summary sends no summary message (pi would send an empty one);
// - every tool result pi sends from an entry that is not erased answers a toolCall sent before it (no orphan results,
//   no empty toolCallId), and every `flowdown.legacyStep` entry stays out of pi's messages;
// - it counts the erased entries pi would show as empty messages, the legacy steps, the calls FlowDown's pairing
//   drops, and the hollow replies FlowDown leaves out (tool calls only, none answered: pi sends them);
// - it counts (no failure) the tool call ids that more than one entry of the file carries, and those pi sends more
//   than once: a deleted reply the converter guessed as a group's owner keeps calls the real reply in another file also
//   has. FlowDown's pairing drops the copy that is not answered in its window; pi sends both, the first unanswered.
// A package without its projection dump fails. Exit status 1 when any file fails or nothing was checked.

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

// The toolCall ids of assistant messages that occur more than once: across `messages`, counted per message.
function repeatedCallIds(messages: Record<string, any>[]): string[] {
	const counts = new Map<string, number>();
	for (const message of messages) {
		if (message?.role !== "assistant" || !Array.isArray(message.content)) continue;
		for (const block of message.content) {
			if (block?.type === "toolCall" && typeof block.id === "string") counts.set(block.id, (counts.get(block.id) ?? 0) + 1);
		}
	}
	return [...counts].filter(([, count]) => count > 1).map(([id]) => id).sort();
}

// pi's path to a leaf (`buildSessionPath` in session-manager.ts, which is not exported): the entry with that id, or the
// last line when there is none, then its parents; a later line with the same id replaces an earlier one. A null leaf
// is an empty path, as in pi. Unlike pi, a parent cycle ends the walk instead of hanging it.
function piPath(entries: Record<string, any>[], leafId?: string | null): Record<string, any>[] {
	if (leafId === null) return [];
	const byId = new Map(entries.map((entry) => [entry.id, entry]));
	const path: Record<string, any>[] = [];
	const seen = new Set<string>();
	let current = (leafId ? byId.get(leafId) : undefined) ?? entries[entries.length - 1];
	while (current && !seen.has(current.id)) {
		seen.add(current.id);
		path.push(current);
		current = current.parentId ? byId.get(current.parentId) : undefined;
	}
	return path.reverse();
}
// As FlowDown's tests compare paths (`FDConv.piLastLinePath`, `livePath`): ids, without erased entries (a compaction
// is never erased) and side entries (`ConversationTree.isSideEntry`).
const isSideEntry = (entry: Record<string, any>) =>
	entry.type === "session_info" || entry.type === "label" || (entry.type === "custom" && entry.customType === "flowdown.meta");
const liveIds = (path: Record<string, any>[]) =>
	path.filter((entry) => !(entry.fd?.erased === true && entry.type !== "compaction") && !isSideEntry(entry)).map((entry) => entry.id as string);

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

type Projected = {
	sourceEntry: { id: string; type?: string; fd?: { erased?: boolean }; message?: { role?: string; content?: unknown } };
	messages: unknown[];
};
// As in FlowDown (`ConversationTree.isInContext`): a compaction never counts as erased (it cannot be erased; pi would
// still compact with it), and an erased assistant that kept its tool calls stays in the context with just those calls.
const keepsToolCalls = (entry: Projected["sourceEntry"]) =>
	entry.type === "message" &&
	entry.message?.role === "assistant" &&
	Array.isArray(entry.message.content) &&
	entry.message.content.some((block: { type?: string } | null) => block?.type === "toolCall");
const isErased = (entry: Projected) =>
	entry.sourceEntry.fd?.erased === true && entry.sourceEntry.type !== "compaction" && !keepsToolCalls(entry.sourceEntry);

// FlowDown's compaction rules (ConversationTree.compactionProblem, ConversationCompaction): a compaction that breaks one
// is not a compaction for FlowDown, so on pi's side it becomes an entry without messages; returns the ids changed.
function applyCompactionRules(entries: Record<string, any>[]): string[] {
	// pi's index: a later line with the same id replaces an earlier one.
	const byId = new Map(entries.map((entry) => [entry.id, entry]));
	const ignored: string[] = [];
	for (const [index, entry] of entries.entries()) {
		if (entry.type !== "compaction") continue;
		const system = entry.systemMessage;
		const noSystem = !system || typeof system !== "object" || system.role !== "system";
		// firstKeptEntryId is looked up on the compaction's own path, the entries above it, as FlowDown does
		// (`compactionProblem(compaction, before: path[..<index])`): an entry with that id on another branch does not count.
		let kept: Record<string, any> | undefined;
		const seen = new Set<string>();
		for (let current = byId.get(entry.parentId); current && !seen.has(current.id); current = byId.get(current.parentId)) {
			seen.add(current.id);
			if (current.id === entry.firstKeptEntryId) {
				kept = current;
				break;
			}
		}
		const keepsResult = kept?.type === "message" && kept.message?.role === "toolResult";
		if (!noSystem && !keepsResult) continue;
		ignored.push(entry.id);
		entries[index] = { type: "custom", customType: "flowdown.ignoredCompaction", id: entry.id, parentId: entry.parentId, timestamp: entry.timestamp };
	}
	return ignored;
}
// An empty compaction summary sends nothing in FlowDown.
const isEmptySummary = (message: Record<string, any>) => message?.role === "compactionSummary" && !message.summary;
let emptySummariesDropped = 0;
const flowdownMessages = (messages: unknown[]) =>
	messages.filter((message) => {
		if (!isEmptySummary(message as Record<string, any>)) return true;
		emptySummariesDropped += 1;
		return false;
	});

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
		failures += 1;
		results.push({ file: name, ok: false, problems: ["no projection dump next to the package"] });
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
	const ignoredCompactions = applyCompactionRules(entries);
	emptySummariesDropped = 0;

	// How pi opens the file: the last line is the leaf. Once erased and side entries are left out, that is usually
	// FlowDown's branch: when the newest entries are erased, pi's path still runs through them (the last line hangs below
	// them), while FlowDown's leaf is the newest entry shown. It is not when the last line is on another branch (the
	// latest retry deleted: pi stops at it, FlowDown at the reply before it). Counted, and checked against what FlowDown
	// expects of pi (`piLastLineOnActiveBranch` in the dump); a writer appends a select to avoid it.
	const fromLastLine = pi.buildSessionProjection(entries);
	const piContext = { messages: fromLastLine.messages, model: fromLastLine.model, thinkingLevel: fromLastLine.thinkingLevel };
	const fromOurLeaf = pi.buildSessionProjection(entries, dump.leafId ?? null);
	const lastLineIds = liveIds(piPath(entries));
	const leafIds = liveIds(piPath(entries, dump.leafId ?? null));
	if (dump.piLastLinePathIds && canonical(lastLineIds) !== canonical(dump.piLastLinePathIds)) {
		problems.push("pi's path from the last line (erased and side entries left out) differs from the one FlowDown computes");
	}
	if (dump.livePathIds && canonical(leafIds) !== canonical(dump.livePathIds)) {
		problems.push("pi's path to FlowDown's leaf (erased and side entries left out) differs from FlowDown's active path");
	}
	const lastLineOnBranch = canonical(lastLineIds) === canonical(leafIds);
	const expectedOnBranch = dump.piLastLineOnActiveBranch ?? true;
	if (lastLineOnBranch !== expectedOnBranch) {
		problems.push(
			lastLineOnBranch
				? "pi's path from the last line is FlowDown's active path, but FlowDown expected pi off its branch"
				: "pi's path from the last line is not FlowDown's active path (erased and side entries left out), and FlowDown expected it to be",
		);
	}
	const kept = (fromOurLeaf.entries as Projected[]).filter((entry) => !isErased(entry));
	emptySummariesDropped = 0;
	const piMessages = flowdownMessages(kept.flatMap((entry) => entry.messages));
	const emptySummaries = emptySummariesDropped;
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
	// What pi sends (from the last line): tool results answer a call sent before them (erased stubs aside: pi shows
	// those as empty results), and legacy steps are never in it.
	const sentCalls = new Set<string>();
	const orphanResults: string[] = [];
	for (const entry of fromLastLine.entries as Projected[]) {
		for (const message of entry.messages as Record<string, any>[]) {
			if (message.role === "assistant" && Array.isArray(message.content)) {
				for (const block of message.content) if (block?.type === "toolCall" && block.id) sentCalls.add(block.id);
			}
			if (message.role === "toolResult" && !isErased(entry) && !(message.toolCallId && sentCalls.has(message.toolCallId))) {
				orphanResults.push(entry.sourceEntry.id);
			}
		}
	}
	if (orphanResults.length > 0) problems.push(`orphan tool results in pi's context: ${orphanResults.slice(0, 5).join(", ")}`);
	const legacySteps = entries.filter((entry: { type: string; customType?: string }) => entry.type === "custom" && entry.customType === "flowdown.legacyStep");
	const legacyStepIds = new Set(legacySteps.map((entry: { id: string }) => entry.id));
	const sentSteps = (fromLastLine.entries as Projected[]).filter((entry) => legacyStepIds.has(entry.sourceEntry.id) && entry.messages.length > 0);
	if (sentSteps.length > 0) problems.push(`legacy steps in pi's messages: ${sentSteps.map((entry) => entry.sourceEntry.id).join(", ")}`);
	const erasedShownByPi = (fromLastLine.entries as Projected[]).filter(isErased).reduce((sum, entry) => sum + entry.messages.length, 0);
	// The same call id in more than one entry (pi's index: the last line with an id) and in what pi sends. Counted only.
	const lastLineById = new Map(entries.map((entry: Record<string, any>) => [entry.id, entry]));
	const duplicateCallIdsInFile = repeatedCallIds([...lastLineById.values()].filter((entry) => entry.type === "message").map((entry) => entry.message));
	const duplicateCallIdsPiSends = repeatedCallIds(piContext.messages as Record<string, any>[]);
	if (problems.length > 0) failures += 1;
	results.push({
		file: name,
		ok: problems.length === 0,
		lines: lineCount,
		piMessages: piContext.messages.length,
		comparedMessages: piMessages.length,
		erasedEntriesPiShowsAsEmptyMessages: erasedShownByPi,
		legacySteps: legacySteps.length,
		flowdownIgnoredCompactions: ignoredCompactions,
		flowdownEmptySummariesNotSent: emptySummaries,
		flowdownPairingDroppedCalls: (dump.droppedToolCallIds ?? []).length,
		flowdownPairingDroppedResults: (dump.droppedToolResultIds ?? []).length,
		flowdownHollowRepliesLeftOut: (dump.hollowAssistantIds ?? []).length,
		duplicateCallIdsInFile,
		duplicateCallIdsPiSends,
		lastLineOffFlowDownBranch: !lastLineOnBranch,
		piModel: piContext.model,
		piThinkingLevel: piContext.thinkingLevel,
		problems,
	});
}

for (const result of results) {
	if (result.lines === undefined) {
		console.log(`FAIL ${result.file}`);
	} else {
		console.log(
			`${result.ok ? "OK  " : "FAIL"} ${result.file}: ${result.lines} lines, pi ${result.piMessages} messages, compared ${result.comparedMessages}, ` +
				`erased shown by pi ${result.erasedEntriesPiShowsAsEmptyMessages}, legacy steps ${result.legacySteps}, ` +
				`FlowDown pairing drops ${result.flowdownPairingDroppedCalls}/${result.flowdownPairingDroppedResults}` +
				((result.flowdownHollowRepliesLeftOut as number) > 0 ? `, hollow replies FlowDown leaves out ${result.flowdownHollowRepliesLeftOut}` : "") +
				((result.duplicateCallIdsInFile as string[]).length > 0 ? `, call ids in more than one entry ${(result.duplicateCallIdsInFile as string[]).join(" ")}` : "") +
				((result.duplicateCallIdsPiSends as string[]).length > 0 ? `, call ids pi sends twice ${(result.duplicateCallIdsPiSends as string[]).join(" ")}` : "") +
				(result.lastLineOffFlowDownBranch ? ", last line off FlowDown's branch (expected)" : "") +
				((result.flowdownIgnoredCompactions as string[]).length > 0 ? `, compactions FlowDown does not apply ${(result.flowdownIgnoredCompactions as string[]).join(" ")}` : "") +
				((result.flowdownEmptySummariesNotSent as number) > 0 ? `, empty summaries not sent ${result.flowdownEmptySummariesNotSent}` : ""),
		);
	}
	for (const problem of result.problems as string[]) console.log(`     ${problem}`);
}
const checked = results.length;
const offBranch = results.filter((result) => result.lastLineOffFlowDownBranch).map((result) => result.file);
console.log(`fdconv pi compatibility: ${checked - failures}/${checked} files match`);
console.log(`pi's last line off FlowDown's branch, as FlowDown expects: ${offBranch.length} file(s)${offBranch.length > 0 ? ` (${offBranch.join(", ")})` : ""}`);
const duplicateTotal = (key: string) => {
	const files = results.filter((result) => ((result[key] as string[] | undefined) ?? []).length > 0);
	const ids = files.reduce((sum, result) => sum + (result[key] as string[]).length, 0);
	return `${ids} in ${files.length} file(s)${files.length > 0 ? ` (${files.map((result) => result.file).join(", ")})` : ""}`;
};
console.log(`duplicate tool call ids (counted, not failures): in more than one entry ${duplicateTotal("duplicateCallIdsInFile")}, sent more than once by pi ${duplicateTotal("duplicateCallIdsPiSends")}`);
if (reportPath) writeFileSync(reportPath, `${JSON.stringify(results, null, 2)}\n`);
process.exit(failures > 0 || checked === 0 ? 1 : 0);
