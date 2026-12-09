/**
 * compactx — pi の compaction アルゴリズムを omp (oh-my-pi) 流に差し替える拡張。
 *
 * pi 本体の compaction は「LLM 要約 1 発」だけなので、
 *   - 要約生成が max_tokens に当たって stopReason: "length" になる
 *     → "generation hit the token cap and the summary is incomplete"
 *   - compaction 全体が失敗 → 発動条件はそのまま残り、毎ターン再試行してトークンを燃やす
 *   - ローカルモデル (maxTokens 8192 等) だと出力予算がそのまま要約上限になる
 * という穴がある。ここを omp の設計で塞ぐ:
 *
 *   (3) compaction 前のツール出力 prune  … `context` で非破壊置換
 *       直近 protectTokens を保護し、節約見込みが minSavings 以上の古い toolResult を
 *       `[Output truncated - N tokens]` にする。prompt cache を壊すコストがあるので
 *       「compaction が近い時だけ」発動 (pruneMinContextRatio)。
 *   (4) 要約チェーン (LLM は最後の手段) … `session_before_compact` を差し替え
 *       ① 出力予算を固定 min(0.8*reserve, 16384, model.maxTokens) / summaryMaxTokens で上書き
 *       ② 入力は 0.8*window - budget を超えたら窓分割 (map-reduce) で要約を継ぐ
 *       ③ length 停止は**捨てずに salvage**（要約末尾に truncated マークを付けて採用）
 *       ④ provider エラーは窓 0.5 → 0.25、terse 指示、予算半減で再試行
 *       ⑤ progress guard：headroom が生まれない compaction はコミットしない
 *       ⑥ 全滅時は LLM を呼ばないローカル要約をコミット → セッションが詰まらない
 *       ⑦ 要約は reasoning: "off"（セッションの thinking level を引き継がない）
 *
 * 設定: ~/.pi/agent/extensions/compactx.json (config.json として宣言)
 *   上書き環境変数 PI_COMPACTX_MODEL / _REASONING / _SUMMARY_MAX_TOKENS / _INPUT_RATIO / _PRUNE
 *   トレース: PI_COMPACTX_DEBUG=1 (stderr)
 * コマンド: /compactx [指示]  /compactx stats
 */

import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { randomUUID } from "node:crypto";

import { convertToLlm, estimateTokens, serializeConversation } from "@earendil-works/pi-coding-agent";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const MAX_SUMMARY_TOKENS = 16384;
const DEFAULT_RESERVE_TOKENS = 16384;
const DEFAULT_SUMMARY_INPUT_WINDOW = 200_000;
const MIN_INPUT_TOKENS = 1024;

const SUMMARIZER_SYSTEM_PROMPT =
	"You are a context summarization assistant. Read a conversation between a user and an AI " +
	"assistant, then produce a structured summary in the exact format requested. " +
	"Do NOT continue the conversation. Do NOT answer questions in the conversation. " +
	"Output ONLY the structured summary. Keep each section concise: report outcomes, do not " +
	"transcribe. Preserve exact file paths, function names, symbols, commands and error messages.";

const SUMMARY_PROMPT = `Summarize the conversation in <conversation> tags.

## Goal
[What the user is trying to accomplish]

## Constraints & Preferences
- [Requirements the user stated]

## Progress
### Done
- [x] [Completed work]

### In Progress
- [ ] [Current work]

### Blocked
- [Issues]

## Key Decisions
- **[Decision]**: [Rationale]

## Next Steps
1. [What should happen next]

## Critical Context
- [Data needed to continue: ids, paths, branch names, commands, error text]

Keep every section under 8 bullets. Prefer terse outcome statements over narration.`;

const UPDATE_PROMPT = `The messages in <conversation> are NEW conversation messages to merge into the
existing summary in <previous-summary>. Update every section in place: keep what is still true, drop
work that is clearly finished. The merged summary must stay under 2000 words.

Sections: ## Goal / ## Constraints & Preferences / ## Progress (Done, In Progress, Blocked) /
## Key Decisions / ## Next Steps / ## Critical Context. Preserve exact file paths, function names and error messages.`;

const PREFIX_PROMPT = `A conversation turn was split by compaction. Summarize the part BEFORE the cut: what the user asked, what the assistant already did (tool calls and their outcomes), and what was still pending. Bullets only, maximum 600 words. Preserve exact paths, commands and error text.`;

/** Effective config: JSON file, then environment. */
function loadConfig(): any {
	const candidates = [`${homedir()}/.pi/agent/extensions/compactx.json`, `${homedir()}/.pi/agent/extensions/compactx/compactx.json`];
	let json: any = {};
	try {
		for (const file of candidates) {
			if (existsSync(file)) {
				json = JSON.parse(readFileSync(file, "utf8"));
				break;
			}
		}
	} catch {
		// Malformed config falls back to defaults; /compactx stats reports the effective values.
	}
	const int = (value: any, fallback: number) => {
		const parsed = Number(value);
		return Number.isFinite(parsed) && parsed > 0 ? Math.floor(parsed) : fallback;
	};
	return {
		model: process.env.PI_COMPACTX_MODEL ?? json.model,
		reasoning: process.env.PI_COMPACTX_REASONING ?? json.reasoning ?? "off",
		summaryMaxTokens: int(process.env.PI_COMPACTX_SUMMARY_MAX_TOKENS, json.summaryMaxTokens) || undefined,
		inputRatio: Number(process.env.PI_COMPACTX_INPUT_RATIO ?? json.inputRatio ?? 0.8),
		prune: String(process.env.PI_COMPACTX_PRUNE ?? json.prune ?? true) !== "false",
		pruneProtectTokens: int(process.env.PI_COMPACTX_PRUNE_PROTECT, json.pruneProtectTokens ?? 40000),
		pruneMinSavings: int(process.env.PI_COMPACTX_PRUNE_MIN_SAVINGS, json.pruneMinSavings ?? 20000),
		pruneMinContextRatio: Number(json.pruneMinContextRatio ?? 0.6),
		minReductionRatio: Number(json.minReductionRatio ?? 0.1),
		debug: process.env.PI_COMPACTX_DEBUG === "1",
	};
}

function textOf(content: any[]): string {
	return (content ?? [])
		.filter((block: any) => block.type === "text")
		.map((block: any) => block.text)
		.join("\n");
}

function splitWindows(text: string, budgetTokens: number): string[] {
	const capChars = Math.max(1024, budgetTokens * 4);
	if (text.length <= capChars) return [text];
	const chunks: string[] = [];
	let current = "";
	for (const line of text.split("\n")) {
		if (current && current.length + line.length + 1 > capChars) {
			chunks.push(current);
			current = line;
		} else {
			current = current ? `${current}\n${line}` : line;
		}
	}
	if (current) chunks.push(current);
	return chunks;
}

function addUsage(total: any, usage: any) {
	if (!usage) return total;
	for (const key of ["input", "output", "cacheRead", "cacheWrite", "totalTokens"]) {
		if (typeof usage[key] === "number") total[key] = (total[key] ?? 0) + usage[key];
	}
	if (usage.cost) {
		total.cost ??= { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 };
		for (const key of ["input", "output", "cacheRead", "cacheWrite", "total"]) {
			if (typeof usage.cost[key] === "number") total.cost[key] += usage.cost[key];
		}
	}
	return total;
}

function fileOpsOf(messages: any[]) {
	const read = new Set<string>();
	const modified = new Set<string>();
	for (const message of messages) {
		if (message?.role !== "assistant") continue;
		for (const block of message.content ?? []) {
			if (block.type !== "toolCall") continue;
			const path = block.arguments?.path ?? block.arguments?.file_path ?? block.arguments?.filePath;
			if (typeof path !== "string") continue;
			if (block.name === "read" || block.name === "find" || block.name === "grep" || block.name === "ls") {
				read.add(path);
			} else {
				modified.add(path);
			}
		}
	}
	return { read: [...read].filter((path) => !modified.has(path)), modified: [...modified] };
}

function carryPreviousFiles(ctx: any) {
	const entries = ctx.sessionManager.getBranch?.() ?? [];
	for (let i = entries.length - 1; i >= 0; i--) {
		const entry: any = entries[i];
		if (entry.type === "compaction" && entry.details?.readFiles) {
			return {
				read: (entry.details.readFiles as string[]) ?? [],
				modified: (entry.details.modifiedFiles as string[]) ?? [],
			};
		}
	}
	return { read: [], modified: [] };
}

function fileTags(readFiles: string[], modifiedFiles: string[]) {
	const tag = (name: string, files: string[]) => (files.length ? `<${name}-files>\n${files.join("\n")}\n</${name}-files>` : "");
	return [tag("read", readFiles), tag("modified", modifiedFiles)].filter(Boolean).join("\n");
}

function localFallbackSummary(messages: any[], reason: string, error: string) {
	const prompts = messages
		.filter((message: any) => message.role === "user")
		.map((message: any) => textOf(message.content))
		.filter((text: string) => text.trim());
	const lastAssistant = [...messages].reverse().find((message: any) => message.role === "assistant");
	const assistantText = lastAssistant ? textOf(lastAssistant.content).slice(0, 1500) : "";
	const counts = new Map<string, number>();
	for (const message of messages) {
		if (message?.role !== "assistant") continue;
		for (const block of message.content ?? []) {
			if (block.type === "toolCall") counts.set(block.name, (counts.get(block.name) ?? 0) + 1);
		}
	}
	return [
		"## Goal",
		prompts.length ? prompts[prompts.length - 1].slice(0, 600) : "(unrecoverable)",
		"",
		"## Progress",
		...prompts.slice(0, -1).slice(-6).map((text: string) => `- [x] ${text.slice(0, 200).replace(/\n/g, " ")}`),
		assistantText ? `- [ ] last assistant turn:\n\`\`\`\n${assistantText}\n\`\`\`` : "- [ ] (no assistant text)",
		"",
		"## Critical Context",
		`- Compaction used the local fallback: no summarizer call succeeded (${error})`,
		`- Trigger: ${reason}; ${messages.length} messages summarized without an LLM summary.`,
		`- Tool calls in the summarized span: ${[...counts].map(([name, count]) => `${name}×${count}`).join(", ") || "none"}`,
		"- Re-read the files below plus the kept recent turns before continuing.",
	].join("\n");
}

export default function compactxExtension(pi: ExtensionAPI) {
	const cfg = loadConfig();

	// -------------------------------------------------------------------------
	// (3) Pre-compaction tool-output pruning. Non-destructive: only the outgoing
	// request changes; the session journal keeps full results.
	// -------------------------------------------------------------------------
	const pruneNotice = (tokens: number) => `[Output truncated - ${tokens} tokens]`;

	pi.on("context", async (event: any, ctx: any) => {
		if (!cfg.prune) return undefined;

		const usage = ctx.getContextUsage?.();
		const window = ctx.model?.contextWindow ?? 0;
		const tokens = usage?.tokens ?? 0;
		// Pruning rewrites an already-sent prefix, which costs one prompt-cache rebuild on
		// cache-aware providers. Only pay it when compaction rebuilds the prefix anyway.
		if (window > 0 && tokens < window * cfg.pruneMinContextRatio) return undefined;

		const messages = event.messages;
		let recent = 0;
		const victims: { index: number; tokens: number }[] = [];
		for (let i = messages.length - 1; i >= 0; i--) {
			const message = messages[i];
			const size = estimateTokens(message);
			if (message.role === "toolResult" && recent > cfg.pruneProtectTokens && message.toolName !== "skill") {
				victims.push({ index: i, tokens: Math.max(1, size) });
			}
			recent += size;
		}

		let savings = 0;
		for (const victim of victims) savings += Math.max(0, victim.tokens - pruneNotice(victim.tokens).length / 4);
		if (cfg.debug) {
			console.error(
				`[compactx] prune check: ctx=${Math.round(tokens)}/${window} victims=${victims.length} savings=${Math.round(savings)} need=${cfg.pruneMinSavings}`,
			);
		}
		if (savings < cfg.pruneMinSavings) return undefined;

		for (const victim of victims) {
			const message = messages[victim.index];
			const notice = pruneNotice(victim.tokens);
			const images = message.content.filter((block: any) => block.type === "image").length;
			message.content = [{ type: "text", text: images > 0 ? `${notice} (${images} images dropped)` : notice }];
		}
		if (cfg.debug) console.error(`[compactx] pruned ${victims.length} tool results, ~${Math.round(savings)} tokens`);
		return { messages };
	});

	// -------------------------------------------------------------------------
	// (4) Custom compaction chain.
	// -------------------------------------------------------------------------
	async function summarizeWindowed(
		ctx: any,
		model: any,
		text: string,
		previousSummary: string | undefined,
		inputBudget: number,
		maxTokens: number,
		signal: AbortSignal,
		customInstructions: string | undefined,
		prompt: string = SUMMARY_PROMPT,
	) {
		const usage: any = {};
		let carried = previousSummary;
		let degraded = false;

		for (const chunk of splitWindows(text, inputBudget)) {
			const active = carried ? UPDATE_PROMPT : prompt;
			const body0 =
				`<conversation>\n${chunk}\n</conversation>\n\n` +
				(carried ? `<previous-summary>\n${carried}\n</previous-summary>\n\n` : "") +
				active +
				(customInstructions ? `\n\nAdditional focus: ${customInstructions}` : "");

			const response = await ctx.modelRegistry.complete(
				model,
				{
					systemPrompt: SUMMARIZER_SYSTEM_PROMPT,
					messages: [{ role: "user", content: [{ type: "text", text: body0 }], timestamp: Date.now() }],
				},
				{
					maxTokens,
					reasoning: cfg.reasoning,
					signal,
					cacheRetention: "none",
					sessionId: randomUUID(),
				},
			);
			addUsage(usage, response.usage);

			if (response.stopReason === "error") throw new Error(response.errorMessage || "summarizer request failed");
			const body = response.content
				.filter((block: any) => block.type === "text")
				.map((block: any) => block.text)
				.join("\n")
				.trim();
			if (!body) throw new Error("summarizer returned no text");

			// omp-style degrade: keep the partial summary, mark it, never discard the compaction.
			if (response.stopReason === "length") {
				carried = `${body}\n[...summary truncated at the output cap]`;
				degraded = true;
			} else {
				carried = body;
			}
		}
		return { text: carried, usage, degraded };
	}

	pi.on("session_before_compact", async (event: any, ctx: any) => {
		const { preparation, signal, reason, customInstructions } = event;
		if (signal.aborted) return { cancel: true };

		const configured = cfg.model
			? ctx.modelRegistry.find(String(cfg.model).split("/")[0], String(cfg.model).split("/").slice(1).join("/"))
			: undefined;
		const model = configured ?? ctx.model;
		if (!model) return undefined; // no model selected: let Pi report its own error

		const toSummarize = preparation.messagesToSummarize ?? [];
		const prefixMessages = preparation.isSplitTurn ? (preparation.turnPrefixMessages ?? []) : [];

		const reserve = preparation.settings?.reserveTokens ?? DEFAULT_RESERVE_TOKENS;
		const modelCap = model.maxTokens && model.maxTokens > 0 ? model.maxTokens : MAX_SUMMARY_TOKENS;
		const outBudget = Math.min(
			cfg.summaryMaxTokens ?? Math.min(Math.floor(0.8 * reserve), MAX_SUMMARY_TOKENS),
			modelCap,
		);
		const window = model.contextWindow && model.contextWindow > 0 ? model.contextWindow : DEFAULT_SUMMARY_INPUT_WINDOW;

		const conversation = serializeConversation(convertToLlm(toSummarize)).trim();
		const prefix = prefixMessages.length ? serializeConversation(convertToLlm(prefixMessages)).trim() : "";

		if (!conversation && !prefix) {
			// Nothing to fold. Summarizing an empty span only grows the context.
			ctx.ui.notify("compactx: nothing to compact (everything fits the keep budget)", "info");
			return { cancel: true };
		}

		const attempts = [
			{ ratio: cfg.inputRatio, budget: outBudget, terse: false },
			{ ratio: 0.5, budget: Math.max(1024, Math.floor(outBudget / 2)), terse: true },
			{ ratio: 0.25, budget: Math.max(512, Math.floor(outBudget / 4)), terse: true },
		];
		const TERSE = "Be extremely terse. Maximum 400 words total. Compress aggressively; keep only what a successor needs to continue.";

		if (cfg.debug) {
			console.error(
				`[compactx] prepare: summarize=${toSummarize.length} prefix=${prefixMessages.length} conversationChars=${conversation.length} prefixChars=${prefix.length} tokensBefore=${preparation.tokensBefore} outBudget=${outBudget}`,
			);
		}

		let lastError = "no attempt ran";
		for (const attempt of attempts) {
			if (signal.aborted) return { cancel: true };
			const inputBudget = Math.max(MIN_INPUT_TOKENS, Math.floor(window * attempt.ratio) - attempt.budget);
			const instructions = attempt.terse ? (customInstructions ? `${customInstructions}\n${TERSE}` : TERSE) : customInstructions;
			try {
				let summary = "";
				const usage: any = {};
				let degraded = false;

				// History span (the usual case).
				if (conversation) {
					const history = await summarizeWindowed(
						ctx,
						model,
						conversation,
						preparation.previousSummary,
						inputBudget,
						attempt.budget,
						signal,
						instructions,
					);
					summary = history.text;
					addUsage(usage, history.usage);
					degraded = history.degraded;
				}

				// Split-turn prefix. Without a history span it IS the whole summary, so it gets
				// the full prompt instead of the short prefix prompt.
				if (prefix) {
					const part = await summarizeWindowed(
						ctx,
						model,
						prefix,
						conversation ? undefined : preparation.previousSummary,
						inputBudget,
						Math.min(attempt.budget, Math.max(1024, Math.floor(0.5 * reserve))),
						signal,
						instructions,
						conversation ? PREFIX_PROMPT : SUMMARY_PROMPT,
					);
					summary = conversation ? `${summary}\n\n---\n\n**Turn Context (split turn):**\n\n${part.text}` : part.text;
					addUsage(usage, part.usage);
					degraded = degraded || part.degraded;
				}

				const own = fileOpsOf([...toSummarize, ...prefixMessages]);
				const carried = carryPreviousFiles(ctx);
				const readFiles = [...new Set([...carried.read, ...own.read])];
				const modifiedFiles = [...new Set([...carried.modified, ...own.modified])];
				const tags = fileTags(readFiles, modifiedFiles);
				const finalSummary = tags ? `${summary}\n\n${tags}` : summary;

				// omp-style progress guard: a compaction that creates no headroom is worse than none.
				let summarized = 0;
				for (const message of [...toSummarize, ...prefixMessages]) summarized += estimateTokens(message);
				if (preparation.previousSummary) summarized -= Math.floor(preparation.previousSummary.length / 4);
				const after =
					preparation.tokensBefore -
					summarized +
					estimateTokens({ role: "user", content: [{ type: "text", text: finalSummary }] });
				if (after >= preparation.tokensBefore * (1 - cfg.minReductionRatio)) {
					// No headroom: fall through to the next attempt (narrower input, terse summary).
					lastError = `no headroom (${preparation.tokensBefore} -> ~${Math.round(after)} tokens)`;
					if (cfg.debug) console.error(`[compactx] progress guard: ${preparation.tokensBefore} -> ${Math.round(after)}`);
					continue;
				}
				if (cfg.debug) console.error(`[compactx] ${reason} summary ${finalSummary.length} chars, degraded=${degraded}`);

				ctx.ui.notify(
					`compactx: ${reason} compaction ${degraded ? "degraded (output cap hit → summary salvaged)" : "ok"} · ` +
						`${preparation.tokensBefore.toLocaleString("en-US")} tokens summarized, output budget ${outBudget}`,
					degraded ? "warning" : "info",
				);

				return {
					compaction: {
						summary: finalSummary,
						firstKeptEntryId: preparation.firstKeptEntryId,
						tokensBefore: preparation.tokensBefore,
						usage,
						details: { readFiles, modifiedFiles },
					},
				};
			} catch (error) {
				lastError = error instanceof Error ? error.message : String(error);
				if (signal.aborted) return { cancel: true };
				ctx.ui.notify(`compactx: summarizer attempt failed (${lastError}) → narrowing input`, "warning");
			}
		}

		// Last resort: commit a local summary so the session keeps running.
		const readFiles = [...new Set([...carryPreviousFiles(ctx).read, ...fileOpsOf([...toSummarize, ...prefixMessages]).read])];
		const modifiedFiles = [
			...new Set([...carryPreviousFiles(ctx).modified, ...fileOpsOf([...toSummarize, ...prefixMessages]).modified]),
		];
		ctx.ui.notify(`compactx: local fallback compaction committed (${lastError})`, "warning");
		const summary = localFallbackSummary([...toSummarize, ...prefixMessages], reason, lastError);
		const tags = fileTags(readFiles, modifiedFiles);
		return {
			compaction: {
				summary: tags ? `${summary}\n\n${tags}` : summary,
				firstKeptEntryId: preparation.firstKeptEntryId,
				tokensBefore: preparation.tokensBefore,
				details: { readFiles, modifiedFiles },
			},
		};
	});

	pi.on("session_compact_failed", async (event: any, ctx: any) => {
		if (event.aborted || event.fromExtension) return;
		ctx.ui.notify(`compactx: compaction still failed (${event.errorMessage ?? "unknown"})`, "error");
	});

	pi.registerCommand("compactx", {
		description: "Compact through the compactx chain (/compactx stats shows config)",
		handler: async (args: string, ctx: any) => {
			if (args.trim() === "stats") {
				const usage = ctx.getContextUsage?.();
				ctx.ui.notify(
					`compactx: model=${cfg.model ?? `${ctx.model?.provider}/${ctx.model?.id}`} reasoning=${cfg.reasoning} ` +
						`summaryMax=${cfg.summaryMaxTokens ?? `min(0.8*reserve,${MAX_SUMMARY_TOKENS})`} inputRatio=${cfg.inputRatio} ` +
						`prune=${cfg.prune} (protect=${cfg.pruneProtectTokens}, minSavings=${cfg.pruneMinSavings}, ` +
						`at ${Math.round(cfg.pruneMinContextRatio * 100)}% of window) · context ` +
						`${Math.round(usage?.tokens ?? 0).toLocaleString("en-US")}/${ctx.model?.contextWindow ?? "?"}`,
					"info",
				);
				return;
			}
			ctx.compact({ customInstructions: args.trim() || undefined });
		},
	});
}
