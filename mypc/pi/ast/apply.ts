/**
 * ast-grep 用のユーティリティ (バイトオフセット → JS 文字添字、差分プレビュー)。
 * ast-grep の JSON は UTF-8 バイトオフセットを出す。JS の文字列添字は UTF-16。
 */

import { spawn } from "node:child_process";
import { writeFile } from "node:fs/promises";

export interface AstMatch {
	file: string;
	text: string;
	replacement?: string;
	replacementOffsets?: { start: number; end: number };
	range: {
		start: { line: number; column: number };
		end: { line: number; column: number };
	};
	language?: string;
	metaVariables?: {
		single?: Record<string, { text: string }>;
		multi?: Record<string, { text: string }[]>;
		composite?: Record<string, unknown>;
	};
}

/** byteOffset (UTF-8) → 文字添字 (UTF-16 code unit) の対応表 */
export function byteToCharMap(text: string): Int32Array {
	const map = new Int32Array(Buffer.byteLength(text, "utf8") + 1).fill(-1);
	let byte = 0;
	let unit = 0;
	map[0] = 0;
	for (const codePoint of text) {
		byte += Buffer.byteLength(codePoint, "utf8");
		unit += codePoint.length;
		map[byte] = unit;
	}
	return map;
}

export function charAtByte(map: Int32Array, byteOffset: number): number {
	if (byteOffset >= map.length) return map.length - 1;
	let index = byteOffset;
	while (index >= 0 && map[index] === -1) index--; // 文字途中のオフセットは前方に丸める
	return index < 0 ? 0 : map[index];
}

/** 置換を適用 (後ろから splice してオフセットのズレを避ける) */
export function applyReplacements(text: string, matches: AstMatch[]): string {
	const map = byteToCharMap(text);
	const ops = matches
		.filter((m) => m.replacement !== undefined && m.replacementOffsets)
		.map((m) => ({
			start: charAtByte(map, m.replacementOffsets!.start),
			end: charAtByte(map, m.replacementOffsets!.end),
			text: m.replacement!,
		}))
		.sort((a, b) => b.start - a.start);
	let out = text;
	for (const op of ops) out = out.slice(0, op.start) + op.text + out.slice(op.end);
	return out;
}

export async function unifiedDiff(label: string, oldText: string, newText: string, cwd: string): Promise<string> {
	if (oldText === newText) return "";
	const tmpPath = `/tmp/pi-ast-diff-${process.pid}-${Math.random().toString(36).slice(2, 8)}`;
	await writeFile(tmpPath, newText, "utf8");
	return new Promise((resolve) => {
		const child = spawn("diff", ["-u", "--label", `${label} (before)`, "--label", `${label} (after)`, "--", label, tmpPath], { cwd });
		let out = "";
		child.stdout.on("data", (d: Buffer) => (out += d.toString()));
		child.on("error", () => resolve(`${label}: ${oldText.split("\n").length} -> ${newText.split("\n").length} lines (diff unavailable)`));
		child.on("close", () => {
			void spawn("rm", ["-f", tmpPath], { cwd });
			resolve(out);
		});
	});
}

export function summarizeMatch(match: AstMatch, cwd: string, maxText = 160): string {
	const file = match.file.startsWith(cwd) ? match.file.slice(cwd.length + 1) : match.file;
	const start = `${match.range.start.line + 1}:${match.range.start.column + 1}`;
	const end = `${match.range.end.line + 1}:${match.range.end.column + 1}`;
	const oneLine = match.text.replace(/\s+/g, " ").trim();
	const body = oneLine.length > maxText ? `${oneLine.slice(0, maxText)}…` : oneLine;
	const vars: string[] = [];
	for (const [name, value] of Object.entries(match.metaVariables?.single ?? {})) vars.push(`${name}=${value.text.replace(/\s+/g, " ").trim().slice(0, 40)}`);
	for (const [name, values] of Object.entries(match.metaVariables?.multi ?? {})) vars.push(`${name}=[${values.map((v) => v.text.replace(/\s+/g, " ").trim().slice(0, 24)).join(", ")}]`);
	return `${file}:${start}-${end}  ${body}${vars.length ? `  {${vars.join(", ")}}` : ""}`;
}
