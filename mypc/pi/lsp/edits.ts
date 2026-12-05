/**
 * LSP の位置・編集操作ユーティリティ。
 * LSP の line / character は 0 ベース・UTF-16 code unit。JS の文字列添字と同じ。
 */

import { spawn } from "node:child_process";
import { mkdir, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import { fileURLToPath } from "node:url";

export interface LspPosition {
	line: number;
	character: number;
}

export interface LspRange {
	start: LspPosition;
	end: LspPosition;
}

export interface LspTextEdit {
	range: LspRange;
	newText: string;
}

export function offsetAt(text: string, pos: LspPosition): number {
	let offset = 0;
	for (let i = 0; i < pos.line; i++) {
		const nl = text.indexOf("\n", offset);
		if (nl === -1) return text.length;
		offset = nl + 1;
	}
	return Math.min(offset + pos.character, text.length);
}

export function applyTextEdits(text: string, edits: LspTextEdit[]): string {
	const withOffsets = edits
		.map((e) => ({ start: offsetAt(text, e.range.start), end: offsetAt(text, e.range.end), newText: e.newText }))
		.sort((a, b) => b.start - a.start || b.end - a.end);
	let out = text;
	for (const edit of withOffsets) out = out.slice(0, edit.start) + edit.newText + out.slice(edit.end);
	return out;
}

export function uriToPath(uri: string): string {
	if (!uri.startsWith("file:")) return uri;
	try {
		return fileURLToPath(uri);
	} catch {
		return uri.replace(/^file:\/\//, "");
	}
}

export interface WorkspaceEditResult {
	files: string[];
	edits: number;
}

export interface PlannedFile {
	oldText: string;
	newText: string;
	edits: number;
	editList: LspTextEdit[];
}

/** WorkspaceEdit を集計して、各ファイルの新内容 (未書き込み) を返す。 */
export async function planWorkspaceEdit(
	workspaceEdit: any,
	readFile: (path: string) => Promise<string>,
): Promise<Map<string, PlannedFile>> {
	const byFile = new Map<string, LspTextEdit[]>();

	const push = (uri: string, edits: LspTextEdit[]) => {
		const path = uriToPath(uri);
		const existing = byFile.get(path);
		if (existing) existing.push(...edits);
		else byFile.set(path, [...edits]);
	};

	for (const change of workspaceEdit?.documentChanges ?? []) {
		if (change.kind === "create" || change.kind === "delete" || change.kind === "rename") continue;
		push(change.textDocument.uri, change.edits);
	}
	for (const [uri, edits] of Object.entries(workspaceEdit?.changes ?? {})) push(uri, edits as LspTextEdit[]);

	const plan = new Map<string, PlannedFile>();
	for (const [path, edits] of byFile) {
		let oldText: string;
		try {
			oldText = await readFile(path);
		} catch {
			continue; // 存在しないファイルへの編集はスキップ
		}
		plan.set(path, { oldText, newText: applyTextEdits(oldText, edits), edits: edits.length, editList: edits });
	}
	return plan;
}

export async function ensureParentDir(path: string): Promise<void> {
	await mkdir(dirname(path), { recursive: true });
}

export async function moveFile(oldPath: string, newPath: string): Promise<void> {
	await ensureParentDir(newPath);
	await rename(oldPath, newPath);
}

/** `diff -u` でプレビューを作る (差分なしなら空文字)。 */
export async function unifiedDiff(label: string, oldText: string, newText: string, cwd: string): Promise<string> {
	if (oldText === newText) return "";
	const tmpPath = `/tmp/pi-lsp-diff-${process.pid}-${Math.random().toString(36).slice(2, 8)}`;
	await writeFile(tmpPath, newText, "utf8");
	return new Promise((resolve) => {
		const child = spawn("diff", ["-u", "--label", `${label} (before)`, "--label", `${label} (after)`, "--", label, tmpPath], {
			cwd,
		});
		let out = "";
		child.stdout.on("data", (d: Buffer) => (out += d.toString()));
		child.on("error", () => resolve(diffFallback(label, oldText, newText)));
		child.on("close", () => {
			void writeFile(tmpPath, "", "utf8").catch(() => {});
			void spawn("rm", ["-f", tmpPath], { cwd });
			resolve(out || diffFallback(label, oldText, newText));
		});
	});
}

function diffFallback(label: string, oldText: string, newText: string): string {
	const oldLines = oldText.split("\n").length;
	const newLines = newText.split("\n").length;
	return `${label}: ${oldLines} -> ${newLines} lines (diff unavailable)`;
}

export function formatPosition(path: string, range: LspRange): string {
	return `${path}:${range.start.line + 1}:${range.start.character + 1}`;
}
