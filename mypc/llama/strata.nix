# Strata (ghcr.io/niko1221/strata) を llama-swap のモデルとして動かす。
# llama/default.nix の llama-swap に対して、モデルエントリと nginx の
# 127.0.0.1:18080 リレー (Authorization 注入) だけを足す。basalt.nix と同型。
#
#   * 3モデルは同一のコンテナ名 `strata` と同一 proxy (18080) を共有する。
#     llama-swap は swap 時に先方を `docker stop` するので同時に起動はしない
#     (16GB VRAM / 62GB RAM では併存不可)。
#   * models は llama/default.nix と同じ /var/lib/llama/models には置かない
#     (Strata は自身のマネージャが /strata-data を使う)。
#   * suspend 前は llama/default.nix の llama-swap-pre-sleep が /api/models/unload
#     を呼ぶ → このコンテナも docker stop で止まる。
{ pkgs, lib, ... }:
let
  docker = lib.getExe' pkgs.docker "docker";
  strata-key = "passwordpassword";
  strata-image = "ghcr.io/niko1221/strata:0.2.28-cuda13";
  proxy-port = 18080;
  container-port = 18081;
  strataCommon = {
    proxy = "http://127.0.0.1:${toString proxy-port}";
    # llama-swap runs this (docker stop) to gracefully unload and
    # free the GPU, instead of letting docker run swallow SIGTERM.
    # unloadTimeout must exceed the docker stop timeout: llama-swap
    # force-kills the docker run client once it expires, which can
    # leave the strata container running and holding its VRAM.
    cmdStop = "${docker} stop --timeout 120 strata";
    unloadTimeout = 150;
  };
in
{
  services.llama-swap.settings.models = {
    "qwen4:35b-a3b" = strataCommon // {
      cmd = ''
        ${docker} run
          --rm
          --name strata
          --device=nvidia.com/gpu=all
          -p 127.0.0.1:${toString container-port}:8080
          --ulimit memlock=-1:-1
          --shm-size 2g
          --stop-timeout 120
          -v /strata-data:/data
          -e PRESET=qwen4-35b-a3b
          -e FAMILY=qwen4-35b-a3b
          -e MODEL=UD-Q4_K_XL
          -e KV=int8
          -e CONTEXT=256k
          -e API_KEY=${strata-key}
          # エンジン起動ごとのGEMMウォームアップ（実測10秒〜5分）を
          # スキップする。初回プロンプトが1〜2.5秒のライブラリ読み込みを
          # 払うだけで、ロード〜初トークンが大幅に短縮される。
          -e STRATA_PREFILL_WARM=0
          # 40GB expert arena への MADV_HUGEPAGE 要求を毎回スキップする。
          # defrag=madvise 下では断片化時にフォルトごとに direct compaction が走
          # り、ロードが数分ストールする既知問題 (strata #2126/#771)。エンジン側の
          # フリーブロックチェックは甘く、通過するとストールしたため無効化する。
          -e STRATA_NO_ARENA_THP=1
          ${strata-image}
      '';
      aliases = [ "qwen4:35b-a3b" ];
    };
    "swift1.5-flash-next:125b-a6b" = strataCommon // {
      cmd = ''
        ${docker} run
          --rm
          --name strata
          --device=nvidia.com/gpu=all
          -p 127.0.0.1:${toString container-port}:8080
          --ulimit memlock=-1:-1
          --shm-size 2g
          --stop-timeout 120
          -v /strata-data:/data
          -e PRESET=swift1.5
          -e FAMILY=swift
          -e MODEL=IQ3_XXS
          -e KV=int8
          -e CONTEXT=256k
          -e API_KEY=${strata-key}
          -e STRATA_PREFILL_WARM=0
          -e STRATA_NO_ARENA_THP=1
          ${strata-image}
      '';
      aliases = [ "swift1.5" ];
    };
    "qwen3.8-flash-next:125b-a6b" = strataCommon // {
      cmd = ''
        ${docker} run
          --rm
          --name strata
          --device=nvidia.com/gpu=all
          -p 127.0.0.1:${toString container-port}:8080
          --ulimit memlock=-1:-1
          --shm-size 2g
          --stop-timeout 120
          -v /strata-data:/data
          -e PRESET=qwen3.8fn
          -e FAMILY=qwen
          -e MODEL=IQ3_XXS
          -e KV=int8
          -e CONTEXT=256k
          -e API_KEY=${strata-key}
          -e STRATA_PREFILL_WARM=0
          -e STRATA_NO_ARENA_THP=1
          ${strata-image}
      '';
      aliases = [ "qwen3.8" ];
    };
  };

  services.nginx.virtualHosts."127.0.0.1:${toString proxy-port}" = {
    # strataは、llama-swapからの全ての通信を許可する。通信制御はllama-swap側の責任とする
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString container-port}";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Authorization "Bearer ${strata-key}";
        proxy_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        allow 127.0.0.1/32;
        deny all;
      '';
    };
    listen = [
      {
        addr = "127.0.0.1";
        port = proxy-port;
      }
    ];
  };
}
