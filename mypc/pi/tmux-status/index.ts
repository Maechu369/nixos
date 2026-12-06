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
 * サブエージェントは通知しない:
 *   pi-subagents / @tintinweb/pi-subagents は**子セッションでも拡張を bind** する
 *   (frontmatter の extensions:/exclude_extensions: で選べるほど明示的に)。だからこの拡張も
 *   子セッションで動く。その pane は親と同じなので、子が 1 ターン終えるたびに ✔ が立ち、
 *   notify.sh が KIND="pi" で呼ばれてスマホ (Discord) に飛ぶ — fan-out 10 なら 10 通。
 *   子セッションの ctx.hasUI は false (SDK 生成は UI 無し = print、`pi -p`/`--mode json` も false)
 *   なので、対話ホスト (TUI / RPC) だけ通す。親 (対話) だけ通知 = 「pi が 1 ターン終えた」元の意味どおり。
 *   2 段目として agents/*.md 側にも exclude_extensions: tmux-status を置いている。
 *
 * 通知先 (配送先は ~/.config/tmux/notify.sh 側で決める):
 *   tmux 内      窓一覧の ✔ (@pi_done、次の run まで残る) + display-message -a (一瞬)
 *   デスクトップ notify-send (見ていない窓だけ)
 *   スマホ       Discord incoming webhook (pi 完了だけ、10 秒集約)
 * 秘密の URL は notify.sh が実行時に /run/secrets/discord-webhook から読む (sops-nix)。
 *
 * 窓名は書き換えない (手動設定にすると pane タイトル = 実行中プログラムの追従が止まり、
 * ターミナルタスクの検知が壊れるため)。
 *
 * tmux の内側でだけ働く (TMUX と TMUX_PANE が無いと no-op)。無効化: PI_TMUX_STATUS=0
 */

import { spawnSync } from "node:child_process";

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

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

/** 対話ホストのセッションか (TUI / RPC)。サブエージェントの子は UI 無し (print / json) なので false。 */
const isParentSession = (ctx: ExtensionContext): boolean => ctx.hasUI;

function setDone(flag: "✔" | ""): void {
	if (!enabled()) return;
	if (flag === "") tmux(["set-option", "-w", "-t", paneId(), "-u", "@pi_done"]);
	else tmux(["set-option", "-w", "-t", paneId(), "@pi_done", flag]);
}

/** notify.sh に渡す実値 (SESSION WINDOW NAME ACTIVE ATTACHED) を tab 区切りで 1 発取得する。 */
function labelFields(): string[] | undefined {
	const line = tmux(["display-message", "-p", "-t", paneId(), "#S\t#I\t#W\t#{window_active}\t#{session_attached}"]);
	if (!line) return undefined;
	const args = line.split("\t");
	return args.length < 5 ? undefined : args;
}

export default function tmuxStatusExtension(pi: ExtensionAPI) {
	// 次の run が始まったら「要確認」を消す
	pi.on("agent_start", async (_event, ctx) => {
		if (!isParentSession(ctx)) return;
		setDone("");
	});

	pi.on("agent_settled", async (event, ctx) => {
		// サブエージェントの完了は通知しない (✔ も親の窓では立てない)
		if (!isParentSession(ctx)) return;
		if (event.aborted) {
			setDone("");
			return;
		}
		setDone("✔");
		const fields = labelFields();
		if (!fields) return;
		// tmux 内: すべてのクライアントのステータス行に (数秒で消える)
		tmux(["display-message", "-a", `Pi 完了: ${fields[2]} (${fields[0]}:${fields[1]})`]);
		// 配送は notify.sh 側 (SESSION WINDOW NAME ACTIVE KIND ATTACHED 順)。
		// 第 5 引数 KIND="pi" でスマホ (Discord) 対象、"見ていない" ゲートは notify.sh が決める。
		spawnSync(NOTIFY_SCRIPT, [fields[0], fields[1], fields[2], fields[3], "pi", fields[4]], {
			stdio: "ignore",
			timeout: 2000,
		});
	});

	// 窓はセッションより長生きする: 取り残したフラグを消す
	// (親だけ: 子セッションの開始/終了で親の窓の ✔ を消さない)
	pi.on("session_start", async (_event, ctx) => {
		if (!isParentSession(ctx)) return;
		setDone("");
	});
	pi.on("session_shutdown", async (_event, ctx) => {
		if (!isParentSession(ctx)) return;
		setDone("");
	});
}
