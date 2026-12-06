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

  # contextWindow は llama.nix の -c / CONTEXT 設定に合わせる
  models = [
    {
      id = "qwen4:35b-a3b";
      contextWindow = 262144;
    }
    {
      id = "swift1.5-flash-next:125b-a6b";
      contextWindow = 262144;
    }
    {
      id = "qwen3.8-flash-next:125b-a6b";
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
  home.file.".pi/agent/models.json".source = json.generate "pi-models.json" {
    providers.llama-swap = {
      baseUrl = "http://localhost:8081/v1";
      api = "openai-completions";
      apiKey = "local";
      models = map (m: {
        id = m.id;
        name = m.id;
        reasoning = false;
        contextWindow = m.contextWindow;
        maxTokens = 8192;
      }) models;
    };
  };

  home.file.".pi/agent/settings.json".source = json.generate "pi-settings.json" {
    defaultProvider = "llama-swap";
    defaultModel = "swift1.5-flash-next:125b-a6b";
    defaultThinkingLevel = "off";
    quietStartup = true;
    theme = "dark";
    # pi-web-access が web_search / fetch_content を登録する (初回起動時に npm からインストール)
    packages = [ "npm:pi-web-access" ];
  };

  # SearXNG を最優先かつ専用に使う。ssrf.allowRanges が無いと LAN アドレスは SSRF ガードで拒否される
  home.file.".pi/agent/web-search.json".source = json.generate "pi-web-search.json" {
    searxngBaseUrl = "http://${searxngAddress}:8080";
    provider = "searxng";
    ssrf.allowRanges = [ "192.168.64.0/24" ];
  };
}
