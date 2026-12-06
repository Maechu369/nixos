# pi

Pi (earendil-works/pi) 用の拡張。Pi 本体には無い **構造化編集** と **LSP** をツールとして追加する。
`tmux-status/` はツールを増やさず、1 ターン完了を tmux とスマホへ通知する。

| 拡張 | ツール | 依存バイナリ |
|---|---|---|
| `ast/` | `ast_grep`, `ast_edit` | `ast-grep` (nixpkgs `ast-grep`, 互換名 `sg`, 環境変数 `PI_AST_GREP` でパス指定可) |
| `lsp/` | `lsp` (+ `/lsp` コマンド) | 言語ごと: `nixd`, `typescript-language-server`, `basedpyright-langserver`, `rust-analyzer`, `gopls`, `bash-language-server`, `yaml-language-server`, `lua-language-server`, `vscode-*-language-server` |
| `tmux-status/` | (ツールなし・イベントのみ) | `tmux` (配送側が `notify-send` / `curl` / `jq`) |

`pi/defaults.nix` が `~/.pi/agent/extensions/{ast,lsp}` へ配置し、`ast-grep` / `nixd` / `typescript-language-server` を
`home.packages` に入れる。他の言語サーバーは使ってから `pi/defaults.nix` の `lspPackages` に追加する。

## ast_grep / ast_edit

```
ast_grep { action: "search", pattern: "pkgs.$P", path: "." }
  → a.nix:3:21-3:30  pkgs.htop  {P=htop}

ast_edit { pattern: "pkgs.$P", rewrite: "$P", path: ".", apply: true }
```

- パターンは tree-sitter の AST マッチ。空白・コメント・整形に依存しない。
- _metavariable_ (`$X`, `$$$`) は `rewrite` で再利用できる (`pkgs.$P` → `$P` で `pkgs.` を落とす 等)。
- `ast_edit` は**既定がプレビュー (diff)**。`apply: true` を渡したときだけ書き込む。
- 書き込みは Pi 組み込み `edit` と同じ per-file mutation queue を通るので、同じターン内の `edit`/`write` と競合しない。
- `kind` (ノード種別でマッチ)、`selector` (パターンから部分抽出)、`strictness` (`cst|smart|ast|relaxed|signature|template`) が使える。
- 言語は拡張子から推定 (`.nix`→nix, `.ts`→ts, `.py`→python, `.rs`→rust, `.go`→go, `.sh`→bash …)。`lang` で上書き。
- `action: "symbols"` は `ast-grep outline`。全言語が対応しているわけではない (Nix は items が空になる)。

**注意**: 構造化書き換えは意味を知らない。`pkgs.$P` → `pkgs-modern.$P` は使用箇所だけを書き換え、
`{ pkgs, ... }` の binder は変えない。識別子の一括改名は下の `lsp rename` を使う。

## lsp

```
lsp { action: "diagnostics", path: "pi/defaults.nix" }
lsp { action: "diagnostics", path: "**/*.nix" }                                            # glob (上限 maxGlobFiles = 20)
lsp { action: "rename", path: "home.nix", line: 12, column: 5, newName: "newName" }        # プレビュー
lsp { action: "rename", ..., apply: true }                                                  # 書き込み
lsp { action: "will_rename_files", path: "modules/foo.nix", newPath: "modules/bar.nix", apply: true }
lsp { action: "references" | "definition" | "type_definition" | "implementation" | "hover" | "symbols", path: "...", line: , column: }
lsp { action: "code_actions", path: "...", line: , column: }                                # quickfix 一覧
lsp { action: "code_actions", ..., apply: true, symbol: "0" | "title 部分一致" | "source.organizeImports" }
lsp { action: "format", path: "...", apply: true }
lsp { action: "capabilities", language: "nix" }                                             # サーバーの capability ダンプ
lsp { action: "request", method: "client/registerCapability", params: "{...}", language: "nix" }
lsp { action: "status" | "stop" }
```

- `line` / `column` は **1 ベース**。
- サーバーは言語ごとに遅延起動 (初回呼び出しで spawn + initialize) し、セッション終了で kill する。
  死んだサーバーは次の呼び出しで自動で再起動する。
- ドキュメントは呼び出しごとにディスクの内容と突き合わせて `didChange` する (全文置換)。
  未保存のバッファは無い — ディスクが正。
- 書き込み系 (`rename` / `will_rename_files` / `format`) は既定が **diff プレビュー**。`apply: true` で書き込む。
- capability 未対応のリクエストはサーバーを落とすことがある (nixd が落ちる) ので、
  事前に capability を見て「未対応」を返す。

### 編集後の自動 diagnostics

`edit` / `write` / `ast_edit` の `tool_result` に、そのファイルの診断を追記する
(omp の writethrough / deferred diagnostics 相当)。

```
Post-edit diagnostics (nix):
bad.nix:3:25 error undefined variable `foo` [sema-undefined-variable]
bad.nix:1:3 warn attribute `pkgs` of argument is not used [sema-unused-def-lambda-noarg-formal]
```

- 対象は `languageFor(path)` がサーバー設定に紐づくファイルだけ (`.md` などは介入しない)。
- 初回はサーバーを起動するので数秒かかる。以降はセッション中は暖かい。
- `autoDiagnosticsMaxMs` (既定 8000ms) で打ち切る — **編集結果を待たせない**。
  間に合わなければ何も追記しない。
- 診断が空なら `Post-edit diagnostics (nix): clean — path` を 1 行追記 (検証の証跡)。
- 自動診断の失敗は編集結果を壊さない (catch して何もしない)。
- 無効化: `~/.pi/agent/lsp.json` に `{ "autoDiagnostics": false }`。

### nixd (Nix) の実測で分かること

| 機能 | nixd 2.9.4 |
|---|---|
| diagnostics | **push 型** (`textDocument/diagnostic` = pull 非対応)。`waitMs` (既定 4000ms) 待つ |
| rename | 対応 (`prepareProvider: true`)。binder と全 call site を同時に書き換える |
| documentSymbol | 対応 |
| formatting | 対応 |
| codeAction | 対応 (`resolveProvider: true`)。`add \`foo\` to formals` 等の quickfix を適用できる |
| workspace/symbol | **非対応** |
| willRenameFiles | **非対応** (ファイル移動時に import 更新はされない。移動後に `references` / `ast_grep` で直す) |
| typeDefinition / implementation | **非対応** (ツール側で「未対応」を返す) |

### 設定 `~/.pi/agent/lsp.json` (任意)

```json
{
  "servers": {
    "nix": { "cmd": "nixd" },
    "ts": { "cmd": "typescript-language-server", "args": ["--stdio"] },
    "py": { "cmd": "basedpyright-langserver", "args": ["--stdio"] }
  },
  "requestTimeoutMs": 30000,
  "diagnosticsWaitMs": 4000,
  "maxResults": 60,
  "autoDiagnostics": true,
  "autoDiagnosticsWaitMs": 2500,
  "autoDiagnosticsMaxMs": 8000,
  "autoDiagnosticsLimit": 8,
  "maxGlobFiles": 20
}
```

`servers` はキー (言語) ごとに既定へマージされる。`cmd` は PATH 上の実行ファイル名か絶対パス。

## 開発メモ

- 拡張は jiti でトランスパイルされる (ビルド不要)。`~/.pi/agent/extensions/<dir>/index.ts` 形式で自動発見。
- 依存は Pi が提供するものだけ (`@earendil-works/pi-coding-agent`, `@earendil-works/pi-ai`, `typebox`, `node:*`)。npm 依存は無い。
- 型は strip-only 変換で通る形にしている (コンストラクタの parameter property などは jiti では動くが node の strip-only で動かない)。
- 手動テスト:
  ```bash
  # 拡張を指して読み込み (開発中は repo へ symlink を張って pi を起動)
  ln -sfn ~/nixos/mypc/pi/lsp ~/.pi/agent/extensions/lsp
  ln -sfn ~/nixos/mypc/pi/ast ~/.pi/agent/extensions/ast
  pi -p "Call lsp with action=diagnostics on <file>"
  ```

## プロンプトコストとツール出し入れ

既定で `lsp` / `ast_grep` / `ast_edit` はアクティブ (3 スニペット + 約 10 行の guideline がシステムプロンプトに足される)。
3〜4B のローカルモデルで軽くしたければ、`~/.pi/agent/settings.json` の `defaultTools` で外す:

```json
{ "defaultTools": ["read", "bash", "edit", "write", "ast_grep"] }
```

セッション中の出し入れは `/tools`。`/lsp status` で起動中のサーバー一覧、`/lsp restart` で再起動。

## tmux-status: 1 ターン完了の通知

「pi が 1 ターンを終えた」を tmux とスマホへ届ける。判定は pi 側にしか無い。

```
窓名 / pane タイトル : pi の起動 (zsh → π - mypc) と終了にしか変わらない。1 ターン完了は現れない
window-renamed フック: ターミナルタスク (ビルド等) の開始・終了を検知する既存の仕組み。pi には効かない
agent_settled        : 1 ターン完了の公式な最終合図 (自動 retry / compaction / follow-up を
                        全部こなして、pi が勝手に走り続けない状態に到達した)。聞くのはこれだけ
```

### コードの所在

| 役割 | 場所 |
|---|---|
| 完了の判定と呼び出し | `pi/tmux-status/index.ts` — `agent_settled` で `@pi_done=✔` を窓に書き、`display-message -a` を出し、`notify.sh` を呼ぶ |
| 配送先の決定 | `component/home/default.nix` の `notifyScript` (`pkgs.writeShellScript "tmux-notify"`) → `xdg.configFile."tmux/notify.sh"`。**静的な `component/home/tmux/notify.sh` は廃止** |
| 窓一覧の表示とフック | `component/home/tmux/tmux.conf` — `window-status-format` の `✔` と `window-renamed` フック |
| 秘密 (Discord URL) | `mypc/pi/notify.nix` (sops secret) → 値は `secrets/secret.yaml` の `discord-webhook` キー |
| 配置 | `pi/defaults.nix` が `~/.pi/agent/extensions/tmux-status` に置く |

`notify.sh` の引数 (位置で決まる):

```
notify.sh <SESSION> <WINDOW> <WINDOW_NAME> <ACTIVE> <KIND> <ATTACHED>
                                        拡張は "pi" を、window-renamed フックは "rename" を渡す
```

### 設定

- **Discord webhook**: `sops secrets/secret.yaml` に `discord-webhook: "https://discord.com/api/webhooks/<id>/<token>"` を追加して switch。
  sops-nix が `/run/secrets/discord-webhook` を **0400 hiroki** でデコードする (`mypc/pi/notify.nix`)。
  生成スクリプトは store 内で world-readable なので **URL を書かない** (実行時に読むだけ)。
- 無効化: `PI_TMUX_STATUS=0` (拡張側)。検証用の差し替え: `PI_NOTIFY_SECRET` / `PI_NOTIFY_STATE` / `PI_NOTIFY_DEBOUNCE`。
- 10 秒集約の状態: `~/.local/state/tmux-notify/last`、失敗ログ: `~/.local/state/tmux-notify/log` (成功時は何も書かない)。

### 通知される条件

| 通知先 | 条件 |
|---|---|
| tmux 窓一覧の `✔` | `agent_settled` (Esc 中断 `aborted` は立てない)。次の `agent_start` で消える。セッション終了でも消す |
| tmux `display-message -a` | 同上。全クライアントのステータス行に一瞬出るだけ |
| デスクトップ `notify-send` | `WINDOW_ACTIVE=0` **または** `SESSION_ATTACHED=0` |
| **スマホ (Discord)** | 上のゲート **かつ** `KIND=pi` **かつ** 前回送信から 10 秒以上 **かつ** `/run/secrets/discord-webhook` が読めて空でなく **かつ** curl が成功 |

`agent_end` は使わない — 自動 retry / compaction / queued follow-up がまだ続くので完了ではない。

**`#{window_active}` の意味**は「そのセッションのカレント窓か」で、「画面に出ているか」ではない。
未接続セッションのカレント窓は `1` になる (実測)。だから `window_active` だけだと 1 セッション 1 窓の pi が
何も通知しない。`session_attached=0` を足して「見ていない場所」にしている。

### 検証

```bash
# 配送だけ叩く (第 5 引数が pi なのでスマホに飛ぶ)
~/.config/tmux/notify.sh 0 2 "test" 1 pi 0     # 未接続セッション → 飛ぶ
~/.config/tmux/notify.sh 0 2 "test" 1 pi 1     # 見ている窓 → 飛ばない
~/.config/tmux/notify.sh 0 2 "test" 0 rename 0 # 窓名検知 → デスクトップだけ

cat ~/.local/state/tmux-notify/log            # 失敗のみ。curl のメッセージにトークンは出ない

# 分離サーバで全経路 (稼働中の tmux サーバを汚さない)
tmux -L t new-session -d -s t -c /tmp && tmux -L t source-file ~/.config/tmux/tmux.conf
tmux -L t send-keys -t t:0.0 "pi -e ~/.pi/agent/extensions/tmux-status/index.ts" Enter; sleep 12
tmux -L t send-keys -t t:0.0 "1から5まで数えて" Enter
tmux -L t show-options -w -t t:0 | grep pi_done   # ✔ が出たら完了検知成功
tmux -L t kill-server
```

### 運用の注意

- **`prefix r` 必須**。`window-renamed` フックは source 時に更新される (古い hook が残ると第 6 引数を渡さない)。
  拡張の変更是 pi 再起動。
- 10 秒集約は**セッション全体で 1 通**。短時間に複数セッションが完了したら最初の 1 通だけスマホに出て、
  残りは `✔` だけになる (`PI_NOTIFY_DEBOUNCE=0` で無効化)。
- Discord 側の制約: webhook あたり約 30 通/60 秒、チャネル共通 5 通/5 秒、`content` 2000 文字、`429` + `Retry-After`。
  webhook URL は**書き込み専用**の秘密 (読取権限は無い)。`notify.sh` は 1 回叩いて終わり — 常駐プロセスも状態も無い。
- 窓名は書き換えない (`rename-window` しない)。手動設定に切り替わると pane タイトル = 実行中プログラムの追従が止まり、
  ターミナルタスクの検知が壊れる。窓名は pane タイトル追従に任せ、拡張はそこへ書き込まない。
- tmux の内側でだけ動く (`TMUX` と `TMUX_PANE` が無いと no-op。SSH 直結・CI では通知しない)。

## Nix 側で必要なタイミング

拡張のコード自体は `~/.pi/agent/extensions` への symlink で動くので、**コード変更には switch 不要**。
以下は `home-manager switch` が必要:

1. 拡張の**恒久配置** (`home.file.".pi/agent/extensions/{ast,lsp}"`) — 手動 symlink を Nix 管理に置き換える。
2. **外部バイナリの追加** (`lspPackages` へ `basedpyright`, `rust-analyzer`, `gopls`, `bash-language-server`,
   `yaml-language-server`, `lua-language-server`, `vscode-langservers-extracted` を足す)。
3. `pi/defaults.nix` の `contextWindow` 等の設定変更 (models.json / settings.json 再生成)。
