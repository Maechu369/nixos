# mypc

メイン環境（デスクトップPC）の設定。AMD CPU + NVIDIA GPU、ZFS、KDE Plasma 6。

- `config.nix` — ホスト固有のメイン設定. `component/` と以下のモジュールをimportsで組み合わせる
- `hardware-configuration.nix` / `extra-hardware-configuration.nix` — ハードウェア設定 (ZFSは `extra-hardware-configuration.nix` 側)
- `home.nix` — Home Manager設定
- `llama/` — llama-swap 配下のモデル群. `llama/default.nix` が llama-cpp-cuda サーバー (`llama.home.arpa`:8081)・nginx virtualHost・suspend 前の unload, `llama/strata.nix` が Strata (qwen4 / swift1.5 / qwen3.8, 127.0.0.1:18080 リレー), `llama/basalt.nix` が Basalt (v0.9.0, Qwen3.8-Flash-Next IQ3_XXS: 設定は `basalt-config.json`、イメージは release の prebuilt archive から `systemctl start basalt-image`、pack は `hf download` で手動取得。`swift1.5-flash-next:125b-a6b-basalt` (alias `swift1.5-basalt`) は ukisai の Swift-1.5 GGUF (IQ3_XXS) を `tools/convert/convert.py --compat-bf16 --sections-from <公式 pack>` で pack 化したものを扱う別設定 `basalt-config-swift.json`、`mistral-5-nano:95b-a7b` (alias `nemochonk`, 95B-A7B MXFP4。公式 pack をそのまま使うので convert なしで `hf download jesdga/Mistral-5-Nano-Basalt` のみ、専用設定は `basalt-config-mistral.json` で adaptive expert tier が Qwen のみのため expert-profile-save 無し、MTP drafter が最大 3 チェーンの測りから spec はこのモデルの既定値 4、RAM expert を page-lock しつつ SSD オフロードを抑えるため `ram-reserve-mib` は 3072 MiB としています)。`llama/basalt-tune.sh` は llama-swap を止めずに (unload API → 計測用コンテナ) pack 設定候補の decode を測る tuner, `llama/comfyui.nix` が ComfyUI 画像生成 (Qwen-Image-2.1)
- `pi/defaults.nix` / `omp.nix` — pi と omp の llama-swap クライアント設定。ComfyUI web UI は `comfyui.home.arpa/` (proxy root)で直接公開し、`llama.home.arpa/comfyui/*` も通す。public からの ComfyUI モデル load/unload API (`/api/models/{load,unload}/comfyui_auto`) は deny。
- `containers/` — NixOSコンテナ gitea / searxng / files (`containers.<name>` + privateNetwork) と nginx virtualHost (ACME)・NAT 設定. `containers/openclaw.nix` は openclaw MicroVM (`192.168.65.2`) へのリバースプロキシで、コンテナではない
- `omp.nix` — omp (oh-my-pi) 設定. llama-swap をプロバイダとして接続
- `nixvim.nix` — ホスト固有のNixvim設定
- `opencode/` — OpenCode設定
- `backup.nix` — borgbackup (毎日, リポジトリ `/mnt/backup/borg-home`)
- `build.nix` — `nix.settings.build-dir = "/build"`
- `audit.nix` — auditd のルール
