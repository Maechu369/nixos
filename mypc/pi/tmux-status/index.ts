/**
 * tmux-status.ts — pi の 1 ターン完了を tmux に知らせる
 *
 * 判定は pi 側にしか無い。窓名 / pane タイトルは pi の起動と終了にしか変わらない
 * (実測: 起動で zsh → π - mypc、実行中も完了後も π - mypc のまま)。既存の
 * window-renamed ベースの完了検知は pi に効かないので、pi 公式の agent_settled を使う。
 *
 *   agent_end      ... 1 つの low-level run が終わっただけ。自動 retry / compaction /
 *                      queued follow-up がまだ続くので「完了」ではない
 *   agent_settled  ... 自動継続しない状態に到達した最終合図 (通知統合用)
 *                      event.aborted = true なら Esc 中断 → 通知しない
 *
 * 通知先:
 *   tmux 内     窓一覧の ✔ (@pi_done、次の run まで残る) + display-message -a (一瞬)
 *   デスクトップ ~/.config/tmux/notify.sh (見ていない窓だけ notify-send)
 *
 * 窓名は書き換えない (手動設定にすると pane タイトル = 実行中プログラムの追従が止まり、
 * ターミナルタスクの検知が壊れるため)。
 *
 * tmux の内側でだけ働く (TMUX と TMUX_PANE が無いと no-op)。無効化: PI_TMUX_STATUS=0
 */

import { spawnSync } from "node:child_process";

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const NOTIFY_SCRIPT = `${process.env.HOME ?? ""}/.config/tmux/notify.sh`;

function enabled(): boolean {
	return process.env.PI_TMUX_STATUS !== "0" && Boolean(process.env.TMUX && process.env.TMUX_PANE);
}

/** tmux クライアントを1回起動する。-t で pane を明示する (-w は「カレント窓」向けになるため、
 *  素で呼ぶと別セッションのカレント窓を汚す)。 */
function tmux(args: string[]): string | undefined {
	if (!enabled()) return undefined;
	const result = spawnSync("tmux", args, { encoding: "utf8", timeout: 2000 });
	if (result.status !== 0) return undefined;
	return result.stdout?.trim();
}

const paneId = (): string => process.env.TMUX_PANE ?? "";

function setDone(flag: "✔" | ""): void {
	if (!enabled()) return;
	if (flag === "") tmux(["set-option", "-w", "-t", paneId(), "-u", "@pi_done"]);
	else tmux(["set-option", "-w", "-t", paneId(), "@pi_done", flag]);
}

/** notify.sh の引数 (SESSION_ID WINDOW_ID WINDOW_NAME WINDOW_ACTIVE)。tab 区切りで受け取る。 */
function labelFields(): string[] | undefined {
	const line = tmux(["display-message", "-p", "-t", paneId(), "#S\t#I\t#W\t#{window_active}"]);
	if (!line) return undefined;
	const args = line.split("\t");
	return args.length < 4 ? undefined : args;
}

export default function tmuxStatusExtension(pi: ExtensionAPI) {
	// 次の run が始まったら「要確認」を消す
	pi.on("agent_start", async () => setDone(""));

	pi.on("agent_settled", async (event) => {
		if (event.aborted) {
			setDone("");
			return;
		}
		setDone("✔");
		const fields = labelFields();
		if (!fields) return;
		// tmux 内: すべてのクライアントのステータス行に (数秒で消える)
		tmux(["display-message", "-a", `Pi 完了: ${fields[2]} (${fields[0]}:${fields[1]})`]);
		// デスクトップ: 見ていない窓だけ notify.sh 側が通知する
		spawnSync(NOTIFY_SCRIPT, fields, { stdio: "ignore", timeout: 2000 });
	});

	// 窓はセッションより長生きする: 取り残したフラグを消す
	pi.on("session_start", async () => setDone(""));
	pi.on("session_shutdown", async () => setDone(""));
}
