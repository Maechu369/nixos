# pi

Pi (earendil-works/pi) 用の拡張。Pi 本体には無い **構造化編集** と **LSP** をツールとして追加する。

| 拡張 | ツール | 依存バイナリ |
|---|---|---|
| `ast/` | `ast_grep`, `ast_edit` | `ast-grep` (nixpkgs `ast-grep`, 互換名 `sg`, 環境変数 `PI_AST_GREP` でパス指定可) |
| `lsp/` | `lsp` (+ `/lsp` コマンド) | 言語ごと: `nixd`, `typescript-language-server`, `basedpyright-langserver`, `rust-analyzer`, `gopls`, `bash-language-server`, `yaml-language-server`, `lua-language-server`, `vscode-*-language-server` |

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

## Nix 側で必要なタイミング

拡張のコード自体は `~/.pi/agent/extensions` への symlink で動くので、**コード変更には switch 不要**。
以下は `home-manager switch` が必要:

1. 拡張の**恒久配置** (`home.file.".pi/agent/extensions/{ast,lsp}"`) — 手動 symlink を Nix 管理に置き換える。
2. **外部バイナリの追加** (`lspPackages` へ `basedpyright`, `rust-analyzer`, `gopls`, `bash-language-server`,
   `yaml-language-server`, `lua-language-server`, `vscode-langservers-extracted` を足す)。
3. `pi/defaults.nix` の `contextWindow` 等の設定変更 (models.json / settings.json 再生成)。
