/**
 * lsp.ts — Pi 用 LSP ツール (nixd / typescript-language-server / basedpyright / rust-analyzer / gopls …)
 *
 * ツール: lsp
 *   diagnostics | hover | definition | type_definition | implementation | references
 *   symbols | workspace_symbols | code_actions | rename | will_rename_files
 *   format | capabilities | request | status | stop
 *
 * コマンド: /lsp [status|servers|restart [lang]|stop]
 *
 * 設定: ~/.pi/agent/lsp.json  (任意)
 *   { "servers": { "nix": { "cmd": "nixd" } }, "requestTimeoutMs": 30000,
 *     "diagnosticsWaitMs": 4000, "maxResults": 60,
 *     "autoDiagnostics": true, "autoDiagnosticsWaitMs": 2500,
 *     "autoDiagnosticsMaxMs": 8000, "autoDiagnosticsLimit": 8 }
 *
 * line / column は 1 ベース。書き込み系 (rename / will_rename_files / format) は
 * apply: true を渡すまでプレビューのみ (diff 表示)。
 */

import { readFile, readdir, writeFile } from "node:fs/promises";
import { existsSync } from "node:fs";
import { relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";

import { withFileMutationQueue, type ExtensionAPI, type ExtensionContext } from "@earendil-works/pi-coding-agent";
import { StringEnum } from "@earendil-works/pi-ai";
import { Type } from "typebox";

import { LspClient } from "./client.ts";
import { languageFor, loadConfig, knownLanguages, CONFIG_PATH, type LspConfig, type ServerDef } from "./servers.ts";
import {
	applyTextEdits,
	formatPosition,
	moveFile,
	planWorkspaceEdit,
	unifiedDiff,
	uriToPath,
	type LspPosition,
	type LspRange,
	type LspTextEdit,
} from "./edits.ts";

interface DocState {
	uri: string;
	version: number;
	text: string;
}

interface ServerState {
	client: LspClient;
	rootUri: string;
	docs: Map<string, DocState>;
}

const ACTIONS = [
	"diagnostics",
	"hover",
	"definition",
	"type_definition",
	"implementation",
	"references",
	"symbols",
	"workspace_symbols",
	"code_actions",
	"rename",
	"will_rename_files",
	"format",
	"capabilities",
	"request",
	"status",
	"stop",
] as const;

const SCHEMA = Type.Object({
	action: StringEnum(ACTIONS, { description: "LSP operation to run" }),
	path: Type.Optional(Type.String({ description: "File path (relative to cwd). Required for file actions. For diagnostics, a glob (e.g. '*.nix', '**/*.ts') checks many files." })),
	line: Type.Optional(Type.Number({ description: "1-based line" })),
	column: Type.Optional(Type.Number({ description: "1-based column" })),
	symbol: Type.Optional(Type.String({ description: "workspace_symbols query; code_actions filter (LSP kind, e.g. source.organizeImports) or selector (0-based index / title substring)" })),
	newName: Type.Optional(Type.String({ description: "New identifier for rename" })),
	newPath: Type.Optional(Type.String({ description: "Destination path for will_rename_files" })),
	method: Type.Optional(Type.String({ description: "Raw LSP method for action=request" })),
	params: Type.Optional(Type.String({ description: "JSON string of raw params for action=request" })),
	language: Type.Optional(Type.String({ description: "Override language detection (nix, ts, py, rs, go, ...)" })),
	apply: Type.Optional(Type.Boolean({ description: "Write edits to disk. Default false = preview diff only." })),
	waitMs: Type.Optional(Type.Number({ description: "Diagnostics settle time (push-based servers)" })),
});

const FILE_ACTIONS = new Set([
	"diagnostics",
	"hover",
	"definition",
	"type_definition",
	"implementation",
	"references",
	"symbols",
	"code_actions",
	"rename",
	"format",
	"will_rename_files",
]);

function sleep(ms: number): Promise<void> {
	return new Promise((r) => setTimeout(r, ms));
}

function clip(text: string, max: number): string {
	return text.length <= max ? text : `${text.slice(0, max)}\n… [truncated ${text.length - max} chars]`;
}

const SKIP_DIRS = new Set([".git", "node_modules", "result", ".cache", "target", "dist", "build", "__pycache__", ".direnv"]);

function globToRegExp(pattern: string): RegExp {
	let re = "^";
	for (let i = 0; i < pattern.length; i++) {
		const c = pattern[i];
		if (c === "*") {
			if (pattern[i + 1] === "*") {
				i++;
				re += ".*";
				if (pattern[i + 1] === "/") i++;
			} else {
				re += "[^/]*";
			}
		} else if (c === "?") re += ".";
		else if ("\\.[]{}()+-^$|/".includes(c)) re += "\\" + c;
		else re += c;
	}
	return new RegExp(`${re}$`);
}

/** cwd からの相対 glob を絶対パスに展開 (SKIP_DIRS は越えない) */
async function expandGlob(cwd: string, pattern: string, limit: number): Promise<string[]> {
	const rx = globToRegExp(pattern.replace(/^\.\//, ""));
	const out: string[] = [];
	const stack = [cwd];
	while (stack.length && out.length < limit) {
		const dir = stack.pop()!;
		let entries: any[] = [];
		try {
			entries = (await readdir(dir, { withFileTypes: true })) as any[];
		} catch {
			continue;
		}
		for (const entry of entries) {
			const absPath = resolve(dir, entry.name);
			if (entry.isDirectory()) {
				if (!SKIP_DIRS.has(entry.name)) stack.push(absPath);
				continue;
			}
			const rel = relative(cwd, absPath);
			if (rx.test(rel)) out.push(absPath);
			if (out.length >= limit) break;
		}
	}
	return out;
}

export default async function lspExtension(pi: ExtensionAPI) {
	// 起動時に一度だけ設定を読む (async factory は Pi が session_start 前に await する)
	const config = await loadConfig();
	const servers = new Map<string, ServerState>();

	async function cfg(): Promise<LspConfig> {
		return config;
	}

	function abs(ctx: ExtensionContext, p: string): string {
		const cleaned = p.trim().replace(/^@/, "");
		return resolve(ctx.cwd, cleaned);
	}

	function display(ctx: ExtensionContext, p: string): string {
		const rel = relative(ctx.cwd, p);
		return rel && !rel.startsWith("..") ? rel : p;
	}

	async function ensureServer(language: string, ctx: ExtensionContext, onUpdate?: (u: any) => void): Promise<ServerState> {
		const conf = await cfg();
		const def = conf.servers[language];
		if (!def) {
			throw new Error(`No language server configured for "${language}". Known: ${knownLanguages(conf).join(", ")}. Config: ${CONFIG_PATH}`);
		}
		const existing = servers.get(language);
		if (existing?.client.alive) return existing;

		onUpdate?.({ content: [{ type: "text", text: `Starting ${def.cmd}…` }], details: {} });
		const client = new LspClient(def.cmd, def.args ?? [], ctx.cwd, def.env);
		// nixd などは workspace/configuration を要求し、null 応答だと評価を落とす。
		client.onServerRequest((method: string, params: any) => {
			if (method === "workspace/configuration") {
				return (params?.items ?? []).map(() => ({
					nixpkgs: {
						eval: { target: "x86_64-linux", maxMemorySize: 256 * 1024 * 1024 },
						format: { enable: true, excludedFiles: [] },
						lint: { attrs: [], ignored: [] },
					},
					nix: { build: {}, formatting: {}, lint: {} },
					nixd: { evaluating: { nixpkgs: [] } },
				}));
			}
			if (method === "workspace/applyEdit") return { applied: true };
			if (method === "workspace/workspaceFolders") return client.workspaceFolders;
			return null;
		});
		const rootUri = pathToFileURL(ctx.cwd).href;
		try {
			await client.initialize(rootUri, ctx.cwd);
		} catch (err) {
			client.kill();
			throw new Error(`Failed to initialize ${def.cmd}: ${(err as Error).message}. Check that "${def.cmd}" is installed and on PATH.`);
		}
		const state: ServerState = { client, rootUri, docs: new Map() };
		servers.set(language, state);
		return state;
	}

	async function openDoc(state: ServerState, path: string): Promise<DocState> {
		const text = await readFile(path, "utf8");
		const uri = pathToFileURL(path).href;
		const current = state.docs.get(path);
		if (!current) {
			state.client.notify("textDocument/didOpen", {
				textDocument: { uri, languageId: languageFor(path) ?? "plaintext", version: 1, text },
			});
			const doc: DocState = { uri, version: 1, text };
			state.docs.set(path, doc);
			return doc;
		}
		if (current.text !== text) {
			current.version += 1;
			current.text = text;
			// range なしの contentChanges = 全文置換 (incremental/full 両対応)
			state.client.notify("textDocument/didChange", { textDocument: { uri, version: current.version }, contentChanges: [{ text }] });
		}
		return current;
	}

	function pos(line: number | undefined, column: number | undefined): LspPosition {
		const l = Math.max(0, (line ?? 1) - 1);
		const c = Math.max(0, (column ?? 1) - 1);
		return { line: l, character: c };
	}

	/**
	 * capability 未対応のリクエストはサーバーを落とすことがある (nixd が落ちる)。
	 * 先に確認して、ツール結果として返す。
	 */
	function unsupported(state: ServerState, label: string): string {
		return `${state.client.label} does not support ${label}.`;
	}

	function toLocations(result: any): Array<{ uri: string; range: LspRange }> {
		const items = Array.isArray(result) ? result : result ? [result] : [];
		return items
			.map((item: any) => ({
				uri: item.targetUri ?? item.uri ? uriToPath(item.targetUri ?? item.uri ?? "") : "",
				range: item.targetSelectionRange ?? item.targetRange ?? item.range,
			}))
			.filter((item) => item.uri && item.range);
	}

	function severityName(sev: number | undefined): string {
		return sev === 1 ? "error" : sev === 2 ? "warn" : sev === 3 ? "info" : "hint";
	}

	/** range+message で重複を除き、severity 順に並べて 1 行ずつに整形する。 */
	function formatDiagnostics(items: any[], rel: string, limit: number): string {
		const seen = new Set<string>();
		const unique = items
			.filter((d: any) => {
				const key = `${d.range?.start?.line}:${d.range?.start?.character}:${d.severity}:${d.message}`;
				if (seen.has(key)) return false;
				seen.add(key);
				return true;
			})
			.sort((a: any, b: any) => (a.severity ?? 4) - (b.severity ?? 4));
		const shown = unique.slice(0, limit);
		const lines = shown.map((d: any) => {
			const range: LspRange = d.range ?? { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } };
			const code = d.code ? ` [${d.code}]` : "";
			return `${formatPosition(rel, range)} ${severityName(d.severity)} ${d.message}${code}`;
		});
		if (unique.length > shown.length) lines.push(`… ${unique.length - shown.length} more diagnostic(s)`);
		return lines.join("\n");
	}

	async function collectDiagnostics(state: ServerState, ctx: ExtensionContext, path: string, doc: DocState, waitMs: number, limit?: number): Promise<string> {
		const conf = await cfg();
		const cap = limit ?? conf.maxResults;
		// pull 対応サーバー (nixd, basedpyright, ts-ls 6+) は textDocument/diagnostic を使う
		if (state.client.capabilities.diagnosticProvider) {
			const res = await state.client.request(
				"textDocument/diagnostic",
				{ textDocument: { uri: doc.uri } },
				Math.max(waitMs, conf.requestTimeoutMs),
			);
			const items: any[] = res?.items ?? [];
			const rel = display(ctx, path);
			if (!items.length) return `No diagnostics for ${rel}`;
			return formatDiagnostics(items, rel, cap);
		}

		// push 型サーバー: didOpen 後の publishDiagnostics を待つ
		const collected: any[] = [];
		const off = state.client.on("textDocument/publishDiagnostics", (params: any) => {
			if (uriToPath(params.uri) === path) collected.push(params);
		});
		state.client.notify("textDocument/didOpen", {
			textDocument: { uri: doc.uri, languageId: languageFor(path) ?? "plaintext", version: doc.version, text: doc.text },
		});
		await sleep(waitMs);
		off();
		const latest = collected.at(-1);
		const items: any[] = latest?.diagnostics ?? [];
		const rel = display(ctx, path);
		if (!items.length) return collected.length ? `No diagnostics for ${rel}` : `No diagnostics reported for ${rel} within ${waitMs}ms (server may need a moment; retry with a larger waitMs)`;
		return formatDiagnostics(items, rel, cap);
	}

	async function applyEdits(
		workspaceEdit: any,
		ctx: ExtensionContext,
		apply: boolean,
	): Promise<{ text: string; files: string[] }> {
		const plan = await planWorkspaceEdit(workspaceEdit, (p) => readFile(p, "utf8"));
		if (plan.size === 0) return { text: "No edits produced by the server.", files: [] };

		const diffs: string[] = [];
		for (const [path, entry] of plan) {
			const diff = await unifiedDiff(display(ctx, path), entry.oldText, entry.newText, ctx.cwd);
			diffs.push(diff || `${display(ctx, path)}: no change (${entry.edits} edit(s))`);
		}

		if (!apply) {
			return {
				text: `Preview only — pass apply: true to write.\n\n${clip(diffs.join("\n\n"), 12000)}`,
				files: [...plan.keys()],
			};
		}

		const written: string[] = [];
		for (const [path, entry] of plan) {
			const absPath = resolve(ctx.cwd, path);
			await withFileMutationQueue(absPath, async () => {
				let current: string;
				try {
					current = await readFile(absPath, "utf8");
				} catch {
					return;
				}
				const next = applyTextEdits(current, (entry as any).editList ?? []);
				if (next !== current) {
					await writeFile(absPath, next, "utf8");
					written.push(path);
				}
			});
		}
		return { text: `Applied edits to ${written.length} file(s): ${written.join(", ")}`, files: written };
	}

	pi.registerTool({
		name: "lsp",
		label: "LSP",
		description:
			"Language-server operations: diagnostics, hover, definition, references, symbols, rename (cross-file), file rename (updates imports), formatting. Positions are 1-based. Write actions preview a diff unless apply: true.",
		promptSnippet: "Code intelligence: diagnostics, definition/references, symbols, cross-file rename, format",
		promptGuidelines: [
			"Use lsp action=diagnostics after editing code to catch type and eval errors instead of running the full build.",
			"Use lsp action=rename for identifier renames (not sed/edit): it rewrites every file the server reports. Preview the diff, then pass apply: true.",
			"Use lsp action=definition or references before editing a symbol to see every call site.",
			"After edit/write, post-edit diagnostics for that file are appended to the tool result automatically. Fix reported errors before finishing.",
		],
		parameters: SCHEMA,

		async execute(_toolCallId, params, signal, onUpdate, ctx) {
			const conf = await cfg();
			if (signal?.aborted) return { content: [{ type: "text", text: "Cancelled" }], details: {} };

			if (params.action === "status") {
				const lines = [...servers.entries()].map(([lang, s]) => `${lang}: ${s.client.label} ${s.client.alive ? "running" : "stopped"} (${s.docs.size} open doc(s))`);
				return { content: [{ type: "text", text: lines.length ? lines.join("\n") : "No language servers running." }], details: {} };
			}
			if (params.action === "stop") {
				for (const s of servers.values()) await s.client.shutdown();
				servers.clear();
				return { content: [{ type: "text", text: "Stopped all language servers." }], details: {} };
			}

			if (params.action === "request") {
				if (!params.method) throw new Error("action=request needs method (and optional params as a JSON string)");
				const language = params.language ?? (params.path ? languageFor(params.path, params.language) : undefined);
				if (!language) throw new Error("action=request needs language (or a path with a known extension)");
				const state = await ensureServer(language, ctx, onUpdate);
				const raw = params.params ? JSON.parse(params.params) : null;
				const result = await state.client.request(params.method, raw, conf.requestTimeoutMs);
				return { content: [{ type: "text", text: clip(JSON.stringify(result, null, 2), 12000) }], details: { result } };
			}

			if (params.action === "workspace_symbols") {
				const query = params.symbol ?? "";
				const language = params.language ?? "nix";
				const state = await ensureServer(language, ctx, onUpdate);
				if (!state.client.capabilities.workspace?.symbolProvider) {
					return { content: [{ type: "text", text: unsupported(state, "workspace/symbol") }], details: {} };
				}
				const result = await state.client.request("workspace/symbol", { query }, conf.requestTimeoutMs);
				const items = (result ?? []).slice(0, conf.maxResults);
				if (!items.length) return { content: [{ type: "text", text: `No symbols matching "${query}"` }], details: {} };
				const lines = items.map((s: any) => {
					const loc = s.location ? uriToPath(s.location.uri) : "";
					return `${s.name} (${s.kind}) ${formatPosition(loc, s.location?.range ?? { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } })}`;
				});
				return { content: [{ type: "text", text: lines.join("\n") }], details: {} };
			}

			if (params.action === "capabilities") {
				const lang = params.language ?? (params.path ? languageFor(abs(ctx, params.path), params.language) : undefined);
				const entries: Array<[string, any]> = [];
				if (lang) {
					const state = await ensureServer(lang, ctx, onUpdate);
					entries.push([lang, state.client.capabilities]);
				} else {
					for (const [key, s] of servers.entries()) entries.push([key, s.client.capabilities]);
				}
				if (!entries.length)
					return { content: [{ type: "text", text: "No servers running. Pass language=<lang> (or path) to start one and dump its capabilities." }], details: {} };
				return { content: [{ type: "text", text: clip(JSON.stringify(Object.fromEntries(entries), null, 2), 12000) }], details: {} };
			}

			// glob diagnostics は「ファイル必須」ブロックより前で処理する (path が glob なので)
			if (params.action === "diagnostics" && params.path?.includes("*")) {
				const all = await expandGlob(ctx.cwd, params.path, conf.maxGlobFiles);
				const files = all.filter((f) => {
					const lang = languageFor(f);
					return lang && conf.servers[lang];
				});
				if (!files.length)
					return { content: [{ type: "text", text: `No files with a configured language server match "${params.path}" (scanned ${all.length} file(s))` }], details: {} };
				const sections: string[] = [];
				for (const file of files) {
					const lang = languageFor(file)!;
					try {
						const state = await ensureServer(lang, ctx, onUpdate);
						const doc = await openDoc(state, file);
						sections.push(await collectDiagnostics(state, ctx, file, doc, params.waitMs ?? Math.min(conf.diagnosticsWaitMs, 2000)));
					} catch (err) {
						sections.push(`${display(ctx, file)}: ${(err as Error).message}`);
					}
				}
				const noisy = sections.filter((s) => !s.startsWith("No diagnostics"));
				const head = `${files.length} file(s) checked, ${noisy.length} with diagnostics`;
				return {
					content: [{ type: "text", text: clip(noisy.length ? `${head}\n\n${noisy.join("\n\n")}` : `${head}: all clean`, 12000) }],
					details: { files },
				};
			}

			// 以下はファイル必須
			if (!params.path) throw new Error(`action=${params.action} needs path`);
			const target = abs(ctx, params.path);
			if (!existsSync(target)) throw new Error(`File not found: ${params.path}`);
			const language = languageFor(target, params.language);
			if (!language) throw new Error(`Cannot infer language for ${params.path}; pass language explicitly`);

			const state = await ensureServer(language, ctx, onUpdate);
			const doc = await openDoc(state, target);
			const position = pos(params.line, params.column);
			const textDocument = { uri: doc.uri };

			switch (params.action) {
				case "diagnostics": {
					const text = await collectDiagnostics(state, ctx, target, doc, params.waitMs ?? conf.diagnosticsWaitMs);
					return { content: [{ type: "text", text: clip(text, 12000) }], details: {} };
				}
				case "hover": {
					if (!state.client.capabilities.hoverProvider) return { content: [{ type: "text", text: unsupported(state, "hover") }], details: {} };
					const res = await state.client.request("textDocument/hover", { textDocument, position }, conf.requestTimeoutMs);
					if (!res) return { content: [{ type: "text", text: "No hover info" }], details: {} };
					const contents = Array.isArray(res.contents) ? res.contents.map((c: any) => (typeof c === "string" ? c : c.value)).join("\n")
						: typeof res.contents === "string" ? res.contents : res.contents?.value ?? "";
					return { content: [{ type: "text", text: clip(contents || "No hover info", 6000) }], details: {} };
				}
				case "definition": {
					if (!state.client.capabilities.definitionProvider && !state.client.capabilities.definitionLinkProvider)
						return { content: [{ type: "text", text: unsupported(state, "definition") }], details: {} };
					const res = await state.client.request("textDocument/definition", { textDocument, position }, conf.requestTimeoutMs);
					const locs = toLocations(res).slice(0, conf.maxResults);
					if (!locs.length) return { content: [{ type: "text", text: "No definition found" }], details: {} };
					return {
						content: [{ type: "text", text: locs.map((l) => formatPosition(display(ctx, l.uri), l.range)).join("\n") }],
						details: {},
					};
				}
				case "type_definition": {
					if (!state.client.capabilities.typeDefinitionProvider)
						return { content: [{ type: "text", text: unsupported(state, "typeDefinition") }], details: {} };
					const res = await state.client.request("textDocument/typeDefinition", { textDocument, position }, conf.requestTimeoutMs);
					const locs = toLocations(res).slice(0, conf.maxResults);
					if (!locs.length) return { content: [{ type: "text", text: "No type definition found" }], details: {} };
					return { content: [{ type: "text", text: locs.map((l) => formatPosition(display(ctx, l.uri), l.range)).join("\n") }], details: {} };
				}
				case "implementation": {
					if (!state.client.capabilities.implementationProvider)
						return { content: [{ type: "text", text: unsupported(state, "implementation") }], details: {} };
					const res = await state.client.request("textDocument/implementation", { textDocument, position }, conf.requestTimeoutMs);
					const locs = toLocations(res).slice(0, conf.maxResults);
					if (!locs.length) return { content: [{ type: "text", text: "No implementations found" }], details: {} };
					return { content: [{ type: "text", text: locs.map((l) => formatPosition(display(ctx, l.uri), l.range)).join("\n") }], details: {} };
				}
				case "references": {
					if (!state.client.capabilities.referencesProvider) return { content: [{ type: "text", text: unsupported(state, "references") }], details: {} };
					const res = await state.client.request(
						"textDocument/references",
						{ textDocument, position, context: { includeDeclaration: true } },
						conf.requestTimeoutMs,
					);
					const locs = toLocations(res).slice(0, conf.maxResults);
					if (!locs.length) return { content: [{ type: "text", text: "No references found" }], details: {} };
					return {
						content: [{ type: "text", text: `${locs.length} reference(s):\n${locs.map((l) => formatPosition(display(ctx, l.uri), l.range)).join("\n")}` }],
						details: {},
					};
				}
				case "symbols": {
					if (!state.client.capabilities.documentSymbolProvider) return { content: [{ type: "text", text: unsupported(state, "documentSymbol") }], details: {} };
					const res = await state.client.request("textDocument/documentSymbol", { textDocument }, conf.requestTimeoutMs);
					const lines: string[] = [];
					const walk = (items: any[], depth: number) => {
						for (const item of items ?? []) {
							lines.push(`${"  ".repeat(depth)}${item.name} (${item.kind}) @${(item.range ?? item.location?.range)?.start?.line + 1 ?? "?"}`);
							if (item.children) walk(item.children, depth + 1);
							if (lines.length > conf.maxResults) return;
						}
					};
					walk(res, 0);
					return { content: [{ type: "text", text: lines.length ? lines.join("\n") : "No symbols" }], details: {} };
				}
				case "code_actions": {
					if (!state.client.capabilities.codeActionProvider)
						return { content: [{ type: "text", text: unsupported(state, "codeAction") }], details: {} };
					const range = { start: position, end: position };
					const selector = (params.symbol ?? "").trim();
					const context: any = { diagnostics: [] };
					// "source.organizeImports" のような LSP kind はサーバー側フィルタに使う
					if (selector.includes(".")) context.only = [selector];
					const res = await state.client.request("textDocument/codeAction", { textDocument, range, context }, conf.requestTimeoutMs);
					const actions: any[] = res ?? [];
					const list = () => actions.map((a: any, i: number) => `${i}: [${a.kind ?? "quickfix"}] ${a.title}`).join("\n");
					if (!actions.length) return { content: [{ type: "text", text: "No code actions" }], details: {} };
					if (params.apply !== true)
						return {
							content: [{ type: "text", text: `${actions.length} code action(s):\n${list()}\n\nApply with apply: true and symbol: <index | title substring | kind>.` }],
							details: {},
						};
					let action: any = /^\d+$/.test(selector)
						? actions[Number(selector)]
						: selector
							? actions.find((a: any) => a.title.toLowerCase().includes(selector.toLowerCase()))
							: undefined;
					if (!action) return { content: [{ type: "text", text: `No code action matches "${selector}". Available:\n${list()}` }], details: {} };
					const title = action.title;
					if ((state.client.capabilities.codeActionProvider as any)?.resolveProvider === true && !action.edit) {
						try {
							action = (await state.client.request("codeAction/resolve", action, conf.requestTimeoutMs)) ?? action;
						} catch {
							// resolve できなくても edit / command があれば適用する
						}
					}
					const parts: string[] = [];
					if (action.edit) {
						const { text } = await applyEdits(action.edit, ctx, true);
						parts.push(`${title}: ${text}`);
					}
					if (action.command) {
						try {
							await state.client.request(
								"workspace/executeCommand",
								{ command: action.command.command, arguments: action.command.arguments ?? [] },
								conf.requestTimeoutMs,
							);
							parts.push(`Executed command ${action.command.command}`);
						} catch (err) {
							parts.push(`Command ${action.command.command} failed: ${(err as Error).message}`);
						}
					}
					if (!parts.length) return { content: [{ type: "text", text: `Action "${title}" has no edit or command to apply` }], details: {} };
					return { content: [{ type: "text", text: clip(parts.join("\n"), 12000) }], details: {} };
				}
				case "rename": {
					if (!params.newName) throw new Error("action=rename needs newName");
					const renameCap = state.client.capabilities.renameProvider;
					if (!renameCap) return { content: [{ type: "text", text: unsupported(state, "rename") }], details: {} };
					const prepareSupported = renameCap === true || renameCap.prepareProvider === true;
					if (prepareSupported) {
						try {
							await state.client.request("textDocument/prepareRename", { textDocument, position }, conf.requestTimeoutMs);
						} catch {
							// prepareRename が失敗しても rename は試みる
						}
					}
					const res = await state.client.request(
						"textDocument/rename",
						{ textDocument, position, newName: params.newName },
						conf.requestTimeoutMs,
					);
					if (!res) return { content: [{ type: "text", text: "Rename produced no edits" }], details: {} };
					const { text, files } = await applyEdits(res, ctx, params.apply === true);
					return { content: [{ type: "text", text: clip(text, 12000) }], details: { files } };
				}
				case "will_rename_files": {
					if (!params.newPath) throw new Error("action=will_rename_files needs newPath");
					const destination = abs(ctx, params.newPath);
					const supportsWillRename = state.client.capabilities.workspace?.fileOperations?.willRename === true;
					const res = supportsWillRename
						? await state.client.request(
								"workspace/willRenameFiles",
								{ files: [{ oldUri: doc.uri, newUri: pathToFileURL(destination).href }] },
								conf.requestTimeoutMs,
							)
						: null;
					const { text, files } = await applyEdits(res, ctx, params.apply === true);
					const note = supportsWillRename
						? ""
						: "\n(note: this language server has no willRenameFiles support, so import/reference updates are not computed. After the move, fix call sites with lsp action=references or ast_grep.)";
					if (params.apply === true) {
						// 参照側を書き終えてから本体を移動する
						await moveFile(target, destination);
						state.docs.delete(target);
						return {
							content: [{ type: "text", text: `${clip(text, 8000)}\nMoved ${params.path} -> ${params.newPath}${note}` }],
							details: { files, moved: destination },
						};
					}
					return {
						content: [{ type: "text", text: `${clip(text, 12000)}\n\nOn apply: ${params.path} -> ${params.newPath}${note}` }],
						details: { files },
					};
				}
				case "format": {
					if (!state.client.capabilities.documentFormattingProvider)
						return { content: [{ type: "text", text: unsupported(state, "formatting") }], details: {} };
					const res = await state.client.request(
						"textDocument/formatting",
						{ textDocument, options: { tabSize: 2, insertSpaces: true } },
						conf.requestTimeoutMs,
					);
					if (!res?.length) return { content: [{ type: "text", text: "No formatting changes" }], details: {} };
					const { text, files } = await applyEdits({ changes: { [doc.uri]: res } }, ctx, params.apply === true);
					return { content: [{ type: "text", text: clip(text, 12000) }], details: { files } };
				}
				default:
					throw new Error(`Unknown action: ${params.action}`);
			}
		},
	});

	pi.registerCommand("lsp", {
		description: "LSP status: /lsp [status|servers|restart <lang>|stop]",
		handler: async (args, ctx) => {
			const parts = args.trim().split(/\s+/);
			const sub = parts[0] || "status";
			if (sub === "stop") {
				for (const s of servers.values()) await s.client.shutdown();
				servers.clear();
				ctx.ui.notify("Stopped all language servers", "info");
				return;
			}
			if (sub === "restart") {
				const lang = parts[1];
				for (const [key, s] of [...servers.entries()]) {
					if (!lang || key === lang) {
						await s.client.shutdown();
						servers.delete(key);
					}
				}
				ctx.ui.notify(lang ? `Restarting ${lang} on next lsp call` : "Restarting all servers on next lsp call", "info");
				return;
			}
			if (sub === "servers") {
				const conf = await cfg();
				ctx.ui.notify(
					Object.entries(conf.servers)
						.map(([lang, def]) => `${lang} -> ${def.cmd} ${(def.args ?? []).join(" ")}`)
						.join("\n"),
					"info",
				);
				return;
			}
			const lines = [...servers.entries()].map(([lang, s]) => `${lang}: ${s.client.label} ${s.client.alive ? "running" : "stopped"}`);
			ctx.ui.notify(lines.length ? lines.join("\n") : "No language servers running", "info");
		},
	});

	// 編集後の自動 diagnostics (omp の writethrough / deferred diagnostics 相当)。
	// edit / write / ast_edit の結果に、そのファイルの診断を追記する。
	// 自動診断でツール結果をブロックしない (autoDiagnosticsMaxMs で打ち切り)。
	const autoInFlight = new Map<string, Promise<string>>();

	pi.on("tool_result", async (event, ctx) => {
		const conf = await cfg();
		if (!conf.autoDiagnostics || event.isError) return;
		if (event.toolName !== "edit" && event.toolName !== "write" && event.toolName !== "ast_edit") return;
		const input = event.input as { path?: string } | undefined;
		if (typeof input?.path !== "string" || !input.path) return;
		const target = abs(ctx, input.path);
		const language = languageFor(target);
		if (!language || !conf.servers[language]) return;
		if (autoInFlight.has(target)) return;

		const run = (async () => {
			const state = await ensureServer(language, ctx);
			const doc = await openDoc(state, target);
			return collectDiagnostics(state, ctx, target, doc, conf.autoDiagnosticsWaitMs, conf.autoDiagnosticsLimit);
		})();
		autoInFlight.set(target, run);
		try {
			const timed = await Promise.race([run, sleep(conf.autoDiagnosticsMaxMs).then(() => null)]);
			if (timed === null) return; // 自動診断が編集を待たせることはない
			if (timed.startsWith("No diagnostics reported")) return; // サーバーがまだ応答していない = 情報なし
			const rel = display(ctx, target);
			const block = timed.startsWith("No diagnostics for")
				? `Post-edit diagnostics (${language}): clean — ${rel}`
				: `Post-edit diagnostics (${language}):\n${timed}`;
			return {
				content: [...event.content, { type: "text", text: block }],
				structuredContent: (event as any).structuredContent,
			};
		} catch {
			return; // 自動診断の失敗で編集結果を壊さない
		} finally {
			autoInFlight.delete(target);
		}
	});

	pi.on("session_shutdown", async () => {
		for (const s of servers.values()) s.client.kill();
		servers.clear();
	});
}
