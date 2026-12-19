# Pi (earendil-works/pi). 最小構成のコーディングエージェント。
# 認証は omp.nix と同じローカル llama-swap を指す (models.json は明示列挙が必須)。
{ pkgs, pi, ... }:
let
  json = pkgs.formats.json { };

  # pi/ (ast, lsp) 用の外部バイナリ。
  #   ast-grep : ast_grep / ast_edit (tree-sitter 50+ 言語)
  #   nixd     : .nix の LSP (diagnostics / rename / willRenameFiles)
  #   typescript-language-server, basedpyright, rust-analyzer, gopls, bash-language-server
  #   は使ってから追加する (lsp.json で servers の追加・差し替えも可能)。
  lspPackages = with pkgs; [
    ast-grep
    nixd
    typescript-language-server
  ];

  # contextWindow は llama/default.nix の -c / CONTEXT 設定に合わせる
  models = [
    {
      id = "mistral-5-nano:95b-a7b";
      contextWindow = 262144;
    }
    {
      id = "qwen4:35b-a3b";
      contextWindow = 262144;
    }
    # swift の Strata 版 (llama/strata.nix)。262k 全量を使いたい時の逃げ道。
    # Basalt 版との切替 — 29 s vs 47 s, decode 163 vs 148 tok/s。
    {
      id = "swift1.5-flash-next:125b-a6b";
      contextWindow = 262144;
    }
    # 同一モデルの Basalt 版 (llama/basalt.nix)。llama-swap が両者を入れ替えるので
    # /model から選べるようにして、クライアント側で併走させない
    {
      id = "swift1.5-flash-next:125b-a6b-basalt";
      # engine 側の max-context が 131072 (llama/basalt-config-swift.json)。
      # 256k 並みの decode 速度 (163 tok/s) を取るために切ったので Strata 版と揃えない
      contextWindow = 131072;
    }
    # qwen3.8 (base) は Basalt 版のみ。Strata 版の qwen3.8 は運用を外した (llama/strata.nix)
    {
      id = "qwen3.8-flash-next:125b-a6b-basalt";
      contextWindow = 262144;
    }
    {
      id = "ornith1.5:35b-a3b";
      contextWindow = 131072;
    }
    {
      id = "qwen3.6:35b-a3b";
      contextWindow = 131072;
    }
    {
      id = "gemma4:12b";
      contextWindow = 131072;
    }
  ];

  # containers/searxng: マイクロVMのプライベートネットワーク側 (ホストからのみ到達、TLS 連鎖不要)
  searxngAddress = "192.168.64.4";
in
{
  home.packages = [ pi.packages.${pkgs.stdenv.hostPlatform.system}.pi ] ++ lspPackages;

  # 構造化編集 (ast_grep / ast_edit) と LSP (lsp) のツールを追加。
  # ~/.pi/agent/extensions/<dir>/index.ts 形式で自動発見される。
  home.file.".pi/agent/extensions/ast".source = ./ast;
  home.file.".pi/agent/extensions/lsp".source = ./lsp;
  # pi の 1 ターン完了を tmux に知らせる (窓一覧の ✔ と notify.sh)。
  # 表示は component/home/tmux/tmux.conf の window-status-format 側。
  home.file.".pi/agent/extensions/tmux-status".source = ./tmux-status;

  # compaction を omp 流に差し替える拡張 (llama-swap の maxTokens 8192 でも壊れない)。
  # 実装は pi/compactx/ を参照。設定は別ファイル (read-only な generated file を壊さない)。
  home.file.".pi/agent/extensions/compactx".source = ./compactx;
  home.file.".pi/agent/extensions/compactx.json".source = ./compactx/config.json;

  # サブエージェント (@tintinweb/pi-subagents: omp の task / yield / worktree 相当)。
  # agents/ はグローバル定義 = ~/.pi/agent/agents/*.md (project の .pi/agents/ が同名に勝つ)。
  # 子セッションでも拡張は bind されるので、agents/*.md 側に exclude_extensions: tmux-status を入れ、
  # tmux-status 側は ctx.mode == "tui" (対話セッション) だけ通知する。= サブエージェント完了はスマホへ飛ばん。
  home.file.".pi/agent/agents".source = ./agents;
  # 拡張自身の設定 (pi の settings.json とは別ファイルなので read-only な generated file を壊さない)。
  # /agents メニューからの保存は read-only だと失敗し "session only; failed to persist" になる —
  # 恒久値はここで宣言する。
  home.file.".pi/agent/subagents.json".source = json.generate "pi-subagents.json" {
    # llama-swap は 1 GPU 交互ロード: 同時 4 まで (omp task.maxConcurrency 32 のローカル版)
    maxConcurrent = 4;
    maxConcurrentNested = 1;
    # omp の task.maxRecursionDepth = 1 相当 (子の子を作らせない)
    maxSubagentDepth = 1;
    # omp の async.enabled 相当: 既定 background job。完了は親の次の境界に届く
    backgroundByDefault = true;
    # omp の task.isolation.enabled 相当 (worktree は tmpdir に作る — repo 内に増えない)
    worktreeIsolation = true;
    # ローカルモデル向け: ツール説明を約 75% 削減 (full は Claude Code 向けの長文)
    toolDescriptionMode = "compact";
    # 子コストを親の /cost に載せる (omp は Agent Hub / registry が集計)
    reportUsage = true;
    showCost = true;
    # 定時起動は親の turn を勝手に走らせて通知を呼ぶので切る
    schedulingEnabled = false;
    # agents/*.md が壊れていたら起動で落とす (別名の agent が走る事故を防ぐ)
    strictAgentFiles = true;
    widgetMode = "background";
    fleetView = true;
  };
  home.file.".pi/agent/models.json".source = json.generate "pi-models.json" {
    providers.llama-swap = {
      baseUrl = "http://localhost:8081/v1";
      api = "openai-completions";
      apiKey = "local";
      # 全モデル vision 対応 (Qwen3.5/3.8 と Gemma 4 は画像エンコーダ込み)。
      # llama-swap -> Basalt/Strata のパックは vision projector をロードして
      # 提供しているので、入力に image を宣言して通してもらう。
      models = map (m: {
        id = m.id;
        name = m.id;
        reasoning = false;
        input = [
          "text"
          "image"
        ];
        contextWindow = m.contextWindow;
        maxTokens = 8192;
      }) models;
    };
  };

  home.file.".pi/agent/settings.json".source = json.generate "pi-settings.json" {
    defaultProvider = "llama-swap";
    # Mistral 5 Nano が既定。Swift の Strata 版 / Basalt 版は /model で選択。
    defaultModel = "mistral-5-nano:95b-a7b";
    defaultThinkingLevel = "off";
    quietStartup = true;
    theme = "dark";
    # pi-web-access が web_search / fetch_content を登録する (初回起動時に npm からインストール)
    # @tintinweb/pi-subagents = サブエージェント拡張 (Agent / get_subagent_result / steer_subagent / SubagentWorkflow)
    packages = [
      "npm:pi-web-access"
      "npm:@tintinweb/pi-subagents"
    ];
  };

  # SearXNG を最優先かつ専用に使う。ssrf.allowRanges が無いと LAN アドレスは SSRF ガードで拒否される
  home.file.".pi/agent/web-search.json".source = json.generate "pi-web-search.json" {
    searxngBaseUrl = "http://${searxngAddress}:8080";
    provider = "searxng";
    ssrf.allowRanges = [ "192.168.64.0/24" ];
  };
}
