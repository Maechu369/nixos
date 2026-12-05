/**
 * ast.ts — Pi 用の構造化編集ツール (ast-grep / tree-sitter 50+ 言語)
 *
 * ツール:
 *   ast_grep  — 構造化パターン検索 (search) / アウトライン (symbols)
 *   ast_edit  — パターン → 書き換え。既定はプレビュー (diff)。apply: true で書き込み。
 *
 * nix 例: ast_grep { pattern: "home.file.$k = { text = $v; }" }
 *        ast_edit { pattern: "pkgs.$P", rewrite: "pkgs.$P", path: "pi/defaults.nix" }
 *
 * 依存: ast-grep (nixpkgs の ast-grep、`sg` でも可、PI_AST_GREP でパス指定可)
 */

import { existsSync } from "node:fs";
import { readFile, writeFile } from "node:fs/promises";
import { relative, resolve } from "node:path";

import { withFileMutationQueue, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { StringEnum } from "@earendil-works/pi-ai";
import { Type } from "typebox";

import { applyReplacements, summarizeMatch, unifiedDiff, type AstMatch } from "./apply.ts";

const EXTENSION_TO_LANG: Record<string, string> = {
	".nix": "nix",
	".ts": "ts",
	".tsx": "tsx",
	".js": "js",
	".jsx": "jsx",
	".mjs": "js",
	".cjs": "js",
	".py": "python",
	".rs": "rust",
	".go": "go",
	".sh": "bash",
	".bash": "bash",
	".yaml": "yaml",
	".yml": "yaml",
	".json": "json",
	".html": "html",
	".css": "css",
	".lua": "lua",
	".toml": "toml",
	".java": "java",
	".c": "c",
	".h": "c",
	".cpp": "cpp",
	".hpp": "cpp",
	".cs": "csharp",
	".rb": "ruby",
	".php": "php",
	".ex": "elixir",
	".exs": "elixir",
	".zig": "zig",
	".md": "markdown",
};

const STRICTNESS = ["cst", "smart", "ast", "relaxed", "signature", "template"] as const;

let binaryPromise: Promise<string> | null = null;

function findBinary(pi: ExtensionAPI): Promise<string> {
	if (binaryPromise) return binaryPromise;
	binaryPromise = (async () => {
		const candidates = [process.env.PI_AST_GREP, "ast-grep", "sg"].filter(Boolean) as string[];
		for (const candidate of candidates) {
			const result = await pi.exec(candidate, ["--version"], { timeout: 5000 });
			if (result.code === 0) return candidate;
		}
		throw new Error("ast-grep not found. Install nixpkgs ast-grep, or set PI_AST_GREP to the binary path.");
	})();
	return binaryPromise;
}

function langFor(path: string, hint?: string): string | undefined {
	if (hint) return hint;
	const dot = path.lastIndexOf(".");
	if (dot === -1) return undefined;
	return EXTENSION_TO_LANG[path.slice(dot).toLowerCase()];
}

function clip(text: string, max: number): string {
	return text.length <= max ? text : `${text.slice(0, max)}\n… [truncated ${text.length - max} chars]`;
}

function patternArgs(params: { pattern?: string; kind?: string; selector?: string; strictness?: string }): string[] {
	const args: string[] = [];
	if (params.pattern) args.push("-p", params.pattern);
	if (params.kind) args.push("-k", params.kind);
	if (params.selector) args.push("--selector", params.selector);
	if (params.strictness) args.push("--strictness", params.strictness);
	return args;
}

function parseMatches(stdout: string): AstMatch[] {
	const trimmed = stdout.trim();
	if (!trimmed) return [];
	try {
		const parsed = JSON.parse(trimmed);
		return Array.isArray(parsed) ? parsed : [parsed];
	} catch {
		return [];
	}
}

export default function astExtension(pi: ExtensionAPI) {
	pi.registerTool({
		name: "ast_grep",
		label: "AST Grep",
		description:
			"Structural code search with ast-grep (tree-sitter). Pattern metavariables ($X, $$$) match AST nodes, so formatting/whitespace/comments do not matter. Returns file:line:col ranges, matched text, and bound metavariables.",
		promptSnippet: "Structural (AST) code search: pattern matching that ignores formatting, plus file outline",
		promptGuidelines: [
			"Use ast_grep instead of grep when the query is about code structure (function shape, import form, attribute sets) rather than literal text.",
			"Use ast_grep before ast_edit to see exactly which nodes a pattern matches.",
		],
		parameters: Type.Object({
			action: StringEnum(["search", "symbols", "files"] as const, { description: "search = pattern matches, symbols = file outline, files = matching file names only" }),
			pattern: Type.Optional(Type.String({ description: "AST pattern with metavariables, e.g. pkgs.$P or home.file.$K = $V" })),
			kind: Type.Optional(Type.String({ description: "Node kind to match (ESQuery style), e.g. function_declaration" })),
			selector: Type.Optional(Type.String({ description: "Node kind to extract from the pattern as the real matcher" })),
			strictness: Type.Optional(StringEnum(STRICTNESS, { description: "Pattern strictness (default smart)" })),
			lang: Type.Optional(Type.String({ description: "ast-grep language (nix, ts, tsx, js, python, rust, go, bash, ...). Inferred from extension when omitted." })),
			path: Type.Optional(Type.String({ description: "File or directory to search. Default: cwd." })),
			limit: Type.Optional(Type.Number({ description: "Max matches to report (default 50)" })),
		}),

		async execute(_id, params, signal, _onUpdate, ctx) {
			const bin = await findBinary(pi);
			const target = resolve(ctx.cwd, (params.path ?? ".").trim().replace(/^@/, ""));
			const lang = langFor(target, params.lang);
			const limit = params.limit ?? 50;

			if (params.action === "symbols") {
				const args = ["outline", "--json=compact", ...(lang ? ["-l", lang] : []), target];
				const result = await pi.exec(bin, args, { cwd: ctx.cwd, signal, timeout: 60000 });
				if (result.code !== 0) throw new Error(`ast-grep outline failed: ${clip(result.stderr, 800)}`);
				const entries = JSON.parse(result.stdout.trim() || "[]") as any[];
				const lines: string[] = [];
				for (const entry of entries) {
					for (const item of entry.items ?? []) {
						lines.push(`${entry.path}:${(item.range?.start?.line ?? 0) + 1}  ${item.name} (${item.kindIdentifier ?? item.kind})`);
						if (lines.length >= limit) break;
					}
				}
				return {
					content: [{ type: "text", text: lines.length ? clip(lines.join("\n"), 8000) : "No outline items (this language may not support outline)." }],
					details: {},
				};
			}

			if (!params.pattern && !params.kind) throw new Error("action=search needs pattern (or kind)");
			const args = ["run", ...patternArgs(params), ...(lang ? ["-l", lang] : []), ...(params.action === "files" ? ["--files-with-matches"] : ["--json=compact"]), target];
			const result = await pi.exec(bin, args, { cwd: ctx.cwd, signal, timeout: 120000 });
			if (result.code !== 0 && !result.stdout.trim()) throw new Error(`ast-grep failed: ${clip(result.stderr, 1200)}`);

			if (params.action === "files") {
				const files = result.stdout.trim().split("\n").filter(Boolean).slice(0, limit);
				return {
					content: [{ type: "text", text: files.length ? files.map((f) => relative(ctx.cwd, f) || f).join("\n") : "No matches" }],
					details: {},
				};
			}

			const matches = parseMatches(result.stdout);
			if (!matches.length) return { content: [{ type: "text", text: `No matches for ${params.pattern ?? params.kind}` }], details: {} };
			const lines = matches.slice(0, limit).map((m) => summarizeMatch(m, ctx.cwd));
			return {
				content: [{ type: "text", text: `${matches.length} match(es)${matches.length > limit ? ` (showing ${limit})` : ""}\n${clip(lines.join("\n"), 12000)}` }],
				details: { count: matches.length },
			};
		},
	});

	pi.registerTool({
		name: "ast_edit",
		label: "AST Edit",
		description:
			"Structural rewrite with ast-grep: pattern + rewrite template applied across files. Metavariables in the pattern are reusable in the rewrite ($X). Default is preview only (diff); pass apply: true to write. Writes go through Pi's per-file mutation queue, same as the built-in edit tool.",
		promptSnippet: "Structural rewrite across files with preview: pattern → replacement, applied only when apply: true",
		promptGuidelines: [
			"Use ast_edit for codemods that touch many files or depend on code structure; use the built-in edit tool for one-off literal edits.",
			"Run ast_edit with the default preview first and check the diff before passing apply: true.",
			"ast_edit rewrites AST nodes, so the pattern must be valid for the file's language; run ast_grep first if it matches nothing.",
		],
		parameters: Type.Object({
			pattern: Type.String({ description: "AST pattern, e.g. import { $X } from 'fs' " }),
			rewrite: Type.String({ description: "Rewrite template, may reuse pattern metavariables" }),
			lang: Type.Optional(Type.String({ description: "ast-grep language. Inferred from path extension when omitted." })),
			path: Type.Optional(Type.String({ description: "File or directory to rewrite. Default: cwd." })),
			kind: Type.Optional(Type.String({ description: "Node kind to match" })),
			selector: Type.Optional(Type.String({ description: "Node kind extracted from the pattern as the matcher" })),
			strictness: Type.Optional(StringEnum(STRICTNESS, { description: "Pattern strictness (default smart)" })),
			apply: Type.Optional(Type.Boolean({ description: "Write the rewrites. Default false = diff preview only." })),
			limit: Type.Optional(Type.Number({ description: "Max replacements to report (default 50)" })),
		}),

		async execute(_id, params, signal, onUpdate, ctx) {
			const bin = await findBinary(pi);
			const target = resolve(ctx.cwd, (params.path ?? ".").trim().replace(/^@/, ""));
			const lang = langFor(target, params.lang);
			const limit = params.limit ?? 50;
			const baseArgs = ["run", ...patternArgs(params), "-r", params.rewrite, ...(lang ? ["-l", lang] : []), "--json=compact", target];

			const run = async () => {
				const result = await pi.exec(bin, baseArgs, { cwd: ctx.cwd, signal, timeout: 120000 });
				if (result.code !== 0 && !result.stdout.trim()) throw new Error(`ast-grep rewrite failed: ${clip(result.stderr, 1200)}`);
				return parseMatches(result.stdout);
			};

			const matches = await run();
			if (!matches.length) return { content: [{ type: "text", text: `No matches for pattern: ${params.pattern}` }], details: {} };

			const byFile = new Map<string, AstMatch[]>();
			for (const match of matches) {
				if (!match.replacement || !match.replacementOffsets) continue;
				const list = byFile.get(match.file);
				if (list) list.push(match);
				else byFile.set(match.file, [match]);
			}
			if (byFile.size === 0) return { content: [{ type: "text", text: "Matches found but no rewrite produced." }], details: {} };

			const total = matches.length;
			onUpdate?.({ content: [{ type: "text", text: `${total} replacement(s) in ${byFile.size} file(s)` }], details: {} });

			if (params.apply !== true) {
				const diffs: string[] = [];
				for (const [file, fileMatches] of byFile) {
					if (!existsSync(file)) continue;
					const oldText = await readFile(file, "utf8");
					const newText = applyReplacements(oldText, fileMatches);
					const diff = await unifiedDiff(relative(ctx.cwd, file) || file, oldText, newText, ctx.cwd);
					diffs.push(diff || `${file}: no textual change (${fileMatches.length} replacement(s))`);
				}
				return {
					content: [{ type: "text", text: `Preview: ${total} replacement(s) in ${byFile.size} file(s). Pass apply: true to write.\n\n${clip(diffs.join("\n\n"), 16000)}` }],
					details: { files: [...byFile.keys()].map((f) => relative(ctx.cwd, f) || f), count: total },
				};
			}

			const written: string[] = [];
			let replacements = 0;
			for (const file of byFile.keys()) {
				const absPath = resolve(file);
				// キュー内で読み直す: 並行する edit/write と同一ファイルの書き込みを直列化し、
				// 最新の内容に対してディスク上の状態から置き換えを再計算する。
				await withFileMutationQueue(absPath, async () => {
					const fresh = await pi.exec(bin, ["run", ...patternArgs(params), "-r", params.rewrite, ...(lang ? ["-l", lang] : []), "--json=compact", absPath], {
						cwd: ctx.cwd,
						signal,
						timeout: 120000,
					});
					const freshMatches = parseMatches(fresh.stdout);
					if (!freshMatches.length) return;
					const oldText = await readFile(absPath, "utf8");
					const newText = applyReplacements(oldText, freshMatches);
					if (newText === oldText) return;
					await writeFile(absPath, newText, "utf8");
					written.push(relative(ctx.cwd, absPath) || absPath);
					replacements += freshMatches.length;
				});
			}
			return {
				content: [{ type: "text", text: written.length ? `Applied ${replacements} replacement(s) in ${written.length} file(s): ${written.join(", ")}` : "Nothing to apply" }],
				details: { files: written, count: replacements },
			};
		},
	});
}
