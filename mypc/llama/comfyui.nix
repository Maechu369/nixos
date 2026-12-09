# 画像生成 (ComfyUI / Qwen-Image-2.1) を llama-swap の load/unload 対象に組み込む。
#
# 方針（evict_cost 不使用・常に1テナント・常駐ゼロ）
#   - routing は書かない = 既定の group ルータ（全モデルが暗黙の1グループ、
#     あるモデルの要求時に他の全モデルを退避）。evict_cost / capacities は使わない。
#   - globalTTL > 0 で無活動モデルはプロセスごと停止 → VRAM/RAM を返す。
#   - ComfyUI は `comfyui_auto` という予約 ID になり、http://:8081/comfyui/ で
#     起動する。frontend の websocket は busy 判定・TTL に効かない（llama-swap 仕様）。
#   - services.llama-swap.settings は freeform submodule なので、ここで models と
#     globalTTL を注入できる。llama/default.nix は変更しない。
{
  pkgs,
  lib,
  ...
}:
let
  docker = lib.getExe' pkgs.docker "docker";
  curl = lib.getExe pkgs.curl;
  jq = lib.getExe pkgs.jq;

  port = 8188;
  comfyHome = "/var/lib/comfyui";
  # sm_120 (RTX 5060 Ti) 向けの CUDA 13 ビルド。日付付き tag で固定する。
  comfyImage = "yanwk/comfyui-boot:cu130-slim-v2-20261202";
  # entrypoint が既に "--listen --port 8188 --enable-manager --enable-manager-legacy-ui"
  # を渡す。ここには上書き・追加するフラグだけ書くこと。
  #   --disable-manager-ui は --enable-manager-legacy-ui と競合して argparse が落ちる
  #   （実imageで確認済み）ので使えない。
  comfyArgs = "--disable-smart-memory --extra-model-paths-config /comfyui-ext-config/extra_model_paths.yaml";

  # 宣言的なモデル群を ComfyUI に教える設定（読み出し専用ディレクトリ向け）。
  # image の entrypoint は /root/ComfyUI に自前バンドルをコピーするので、
  # /root/ComfyUI/models を read-only でマウントするとコピーが失敗する。
  # そのため extra_model_paths 経由で外部ディレクトリを参照する。
  extraModelPaths = pkgs.writeText "extra_model_paths.yaml" ''
    qwen_image_2_1:
      base_path: /comfyui-ext/
      diffusion_models: diffusion_models
      text_encoders: text_encoders
      vae: vae
      loras: loras
  '';

  fetchModel =
    url: hash:
    pkgs.fetchurl {
      inherit url hash;
    };

  # Qwen-Image-2.1 int8 系（16 GB 前提の量子化）。読み出し専用でマウントし、
  # モデルの追加・更新は常にこの Nix 表現経由でおこなう。
  # hash は fakeHash で一度ビルドして回収した実値。
  #
  # 注意: linkFarm はシンボリックリンクなので、/nix/store を中に持たない
  # コンテナでは解決できずに「not found」になる（実環境で確認済み）。
  # そこでファイル単位で bind mount する（複製もハッシュ計算も発生しない）。
  qwenImageModels = [
    {
      rel = "diffusion_models/qwen_image_2.1_int8_convrot.safetensors";
      src = fetchModel "https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_int8_convrot.safetensors" "sha256-y3QRPLA/rs15YRsB/X/WQvCqYNbwuVCGq+4hTXXqpX0=";
    }
    {
      rel = "diffusion_models/qwen_image_2.1_turbo_int8_convrot.safetensors";
      src = fetchModel "https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_turbo_int8_convrot.safetensors" "sha256-gUSgGClkqoQDrW28AR24NzBBZ9I1Fhuaq6qFMulnMUw=";
    }
    {
      rel = "text_encoders/qwen3vl_8b_int8_convrot.safetensors";
      src = fetchModel "https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3vl_8b_int8_convrot.safetensors" "sha256-i/0PbhKr8tLWl+zIiOXpCw1nQdZwjwV5n1OvpWBFLo8=";
    }
    {
      rel = "vae/qwen_image_2.1_vae_bf16.safetensors";
      src = fetchModel "https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/vae/qwen_image_2.1_vae_bf16.safetensors" "sha256-uyH3RzBR4aw2hRXdPy4VzUTXoRdI7ogj4d3KPkh2t8k=";
    }
    {
      rel = "loras/qwen_image_2.1_turbo_lora_avg_rank_178_bf16.safetensors";
      src = fetchModel "https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/loras/qwen_image_2.1_turbo_lora_avg_rank_178_bf16.safetensors" "sha256-II3UMlDh4BRnuhkFcq4ucQenhw7B/wJrxl95H6HoDpU=";
    }
  ];

  modelMounts = lib.concatMapStringsSep " \\\n      " (
    m: "-v ${m.src}:/comfyui-ext/${m.rel}:ro"
  ) qwenImageModels;

  # cmd: モデル要求時にコンテナを起動する。exec しているので SIGTERM が
  # docker クライアントに直接届く。
  comfyStart = pkgs.writeShellScript "comfyui-start" ''
    set -u
    # 前回の異常終了で残った同名コンテナを掃除してから起動する。
    ${docker} rm -f comfyui_auto >/dev/null 2>&1 || true
    exec ${docker} run --rm --name comfyui_auto \
      --device=nvidia.com/gpu=all \
      -p 127.0.0.1:${toString port}:${toString port} \
      ${modelMounts} \
      -v ${extraModelPaths}:/comfyui-ext-config/extra_model_paths.yaml:ro \
      -v ${comfyHome}/input:/root/ComfyUI/input \
      -v ${comfyHome}/output:/root/ComfyUI/output \
      -v ${comfyHome}/user:/root/ComfyUI/user \
      -v ${comfyHome}/custom_nodes:/root/ComfyUI/custom_nodes \
      -v ${comfyHome}/cache:/root/.cache \
      -e CLI_ARGS="${comfyArgs}" \
      ${comfyImage}
  '';

  # cmdStop: レンダ完了を待って /free で VRAM を返し、最後にコンテナを止める。
  # llama-swap は「モデルが unload された」ことをプロセス終了でしか判断しないため、
  # /free だけでも docker stop まで行う（順序の理由は llama-swap docs 参照）。
  comfyStop = pkgs.writeShellScript "comfyui-stop" ''
    set -u
    url="http://127.0.0.1:${toString port}"
    # 1. キューが空になるのを待つ（最大60秒）。生成の途中で GPU を奪わない。
    for _ in $(seq 1 30); do
      if ${curl} -fsS -m 10 "$url/prompt" 2>/dev/null | ${jq} -e '.queue_remaining == 0' >/dev/null 2>&1; then
        break
      fi
      sleep 2
    done
    # 2. モデルを VRAM から下ろす。失敗しても停止は続ける。
    ${curl} -fsS -m 15 -X POST "$url/free" \
      -H "Content-Type: application/json" \
      -d '{"unload_models": true, "free_memory": true}' >/dev/null 2>&1 || true
    # 3. コンテナを停止 → VRAM は完全に解放される。
    ${docker} stop --timeout 30 comfyui_auto
  '';
in
{
  services.llama-swap.settings = {
    # 常駐ゼロ: 無活動モデルはプロセスごと停止させる（冷起動は許容済み）。
    globalTTL = 300;
    # 冷起動中、ローディング状態をクライアントの reasoning に流す。
    sendLoadingState = true;

    models.comfyui_auto = {
      # ComfyUI に /health は無い。root が 200 を返すようになったら起動完了。
      checkEndpoint = "/";
      # OpenAI 互換エンドポイントのモデル一覧には出さない（/comfyui/ 専用）。
      unlisted = true;
      # frontend の websocket は TTL を伸ばさない（llama-swap 仕様）ので余裕を取る。
      ttl = 900;
      # /free 待機 + docker stop に時間がかかる。
      unloadTimeout = 180;
      proxy = "http://127.0.0.1:${toString port}";
      cmd = "${comfyStart}";
      cmdStop = "${comfyStop}";
    };
  };

  # コンテナが書き込む状態置き場（モデルファイルは読み出し専用でマウント）。
  systemd.tmpfiles.rules = [
    "d ${comfyHome} 0755 root root -"
    "d ${comfyHome}/input 0755 root root -"
    "d ${comfyHome}/output 0755 root root -"
    "d ${comfyHome}/user 0755 root root -"
    "d ${comfyHome}/custom_nodes 0755 root root -"
    "d ${comfyHome}/cache 0755 root root -"
  ];
}
