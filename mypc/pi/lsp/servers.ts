/**
 * 言語サーバー定義と ~/.pi/agent/lsp.json による上書き。
 */

import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

export interface ServerDef {
	cmd: string;
	args?: string[];
	env?: Record<string, string>;
	/** 追加で起動するサーバー (例: nix + bash など) */
	extra?: ServerDef[];
}

export interface LspConfig {
	servers: Record<string, ServerDef>;
	requestTimeoutMs: number;
	diagnosticsWaitMs: number;
	maxResults: number;
	/** edit/write 後に自動で diagnostics を tool result へ足すか */
	autoDiagnostics: boolean;
	/** 自動 diagnostics の待ち時間 (push 型サーバー) */
	autoDiagnosticsWaitMs: number;
	/** 自動 diagnostics の上限。超えたらブロックせず打ち切る */
	autoDiagnosticsMaxMs: number;
	/** 自動 diagnostics で各行列を何件に絞るか */
	autoDiagnosticsLimit: number;
	/** diagnostics で glob を渡したときに処理するファイル数の上限 */
	maxGlobFiles: number;
}

const DEFAULT_SERVERS: Record<string, ServerDef> = {
	nix: { cmd: "nixd" },
	ts: { cmd: "typescript-language-server", args: ["--stdio"] },
	tsx: { cmd: "typescript-language-server", args: ["--stdio"] },
	js: { cmd: "typescript-language-server", args: ["--stdio"] },
	jsx: { cmd: "typescript-language-server", args: ["--stdio"] },
	mjs: { cmd: "typescript-language-server", args: ["--stdio"] },
	cjs: { cmd: "typescript-language-server", args: ["--stdio"] },
	py: { cmd: "basedpyright-langserver", args: ["--stdio"] },
	rs: { cmd: "rust-analyzer" },
	go: { cmd: "gopls" },
	sh: { cmd: "bash-language-server", args: ["start"] },
	bash: { cmd: "bash-language-server", args: ["start"] },
	yaml: { cmd: "yaml-language-server", args: ["--stdio"] },
	yml: { cmd: "yaml-language-server", args: ["--stdio"] },
	json: { cmd: "vscode-json-language-server", args: ["--stdio"] },
	html: { cmd: "vscode-html-language-server", args: ["--stdio"] },
	css: { cmd: "vscode-css-language-server", args: ["--stdio"] },
	lua: { cmd: "lua-language-server" },
};

const EXTENSION_TO_LANGUAGE: Record<string, string> = {
	".nix": "nix",
	".ts": "ts",
	".tsx": "tsx",
	".js": "js",
	".jsx": "jsx",
	".mjs": "mjs",
	".cjs": "cjs",
	".py": "py",
	".rs": "rs",
	".go": "go",
	".sh": "sh",
	".bash": "bash",
	".yaml": "yaml",
	".yml": "yml",
	".json": "json",
	".html": "html",
	".css": "css",
	".lua": "lua",
};

export const CONFIG_PATH = join(homedir(), ".pi", "agent", "lsp.json");

export async function loadConfig(): Promise<LspConfig> {
	const config: LspConfig = {
		servers: { ...DEFAULT_SERVERS },
		requestTimeoutMs: 30000,
		diagnosticsWaitMs: 4000,
		maxResults: 60,
		autoDiagnostics: true,
		autoDiagnosticsWaitMs: 2500,
		autoDiagnosticsMaxMs: 8000,
		autoDiagnosticsLimit: 8,
		maxGlobFiles: 20,
	};
	try {
		const raw = JSON.parse(await readFile(CONFIG_PATH, "utf8"));
		if (raw.servers) {
			for (const [lang, def] of Object.entries(raw.servers)) {
				config.servers[lang] = { ...config.servers[lang], ...(def as ServerDef) };
			}
		}
		if (typeof raw.requestTimeoutMs === "number") config.requestTimeoutMs = raw.requestTimeoutMs;
		if (typeof raw.diagnosticsWaitMs === "number") config.diagnosticsWaitMs = raw.diagnosticsWaitMs;
		if (typeof raw.maxResults === "number") config.maxResults = raw.maxResults;
		if (typeof raw.autoDiagnostics === "boolean") config.autoDiagnostics = raw.autoDiagnostics;
		if (typeof raw.autoDiagnosticsWaitMs === "number") config.autoDiagnosticsWaitMs = raw.autoDiagnosticsWaitMs;
		if (typeof raw.autoDiagnosticsMaxMs === "number") config.autoDiagnosticsMaxMs = raw.autoDiagnosticsMaxMs;
		if (typeof raw.autoDiagnosticsLimit === "number") config.autoDiagnosticsLimit = raw.autoDiagnosticsLimit;
		if (typeof raw.maxGlobFiles === "number") config.maxGlobFiles = raw.maxGlobFiles;
	} catch {
		// lsp.json は任意
	}
	return config;
}

export function languageFor(path: string, hint?: string): string | undefined {
	if (hint) return hint;
	const dot = path.lastIndexOf(".");
	if (dot === -1) return undefined;
	return EXTENSION_TO_LANGUAGE[path.slice(dot).toLowerCase()];
}

export function knownLanguages(config: LspConfig): string[] {
	return Object.keys(config.servers);
}
