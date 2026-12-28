# Basalt (jesdga95/basalt v${basalt-version}) を llama-swap の一モデルとして追加する。
# Strata 版 (llama/strata.nix) と同型: docker run → 127.0.0.1:<host-port> → nginx が
# Authorization を注入 → llama-swap は proxy 経由で叩く。
#
# イメージはリリース添付の prebuilt archive (basalt-v${basalt-version}-linux-x64.tar.gz) を
# 展開したもの。CUDA 13 ランタイム (libcudart / libcublas / libcublasLt)、
# libstdc++、glibc の loader、Python 3.12 + サーバーの依存を nixpkgs から乗せる。
# nvcc ビルドはしない (Dockerfile 経由のビルドは 20〜40 分かかった)。
#
# ── 初回 ──────────────────────────────────────────────────────────
#   sudo systemctl start basalt-image   # 数十秒: streamLayeredImage → docker load
#   pack (87.6GB) は hf を手で流す (llama/default.nix と同じ models ディレクトリ):
#     hf download jesdga/Qwen3.8-Flash-Next-Basalt Qwen3.8-FN-UD-IQ3_XXS.basalt \
#       --local-dir /var/lib/llama/models
#
# GSQ-RCO IQ3_XXS (Strata で使っている重文) を流用する変換はソースツリーが要る
# (archive の tools/ に convert.py は同梱されない):
#   git clone --depth 1 -b v${basalt-version} https://github.com/jesdga95/basalt /srv/basalt-src
#   docker run --rm -v /var/lib/llama/models:/models -v /srv/basalt-src/tools:/tools \
#     basalt:${basalt-version} python /tools/convert/convert.py \
#       --gguf /models/Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf \
#       --sections-from /models/Qwen3.8-FN-UD-IQ3_XXS.basalt \
#       --out /models/FN-GSQ-IQ3_XXS.basalt
#   …その際は basalt-config.json の "model" を変換後ファイルに合わせる
#
# ── 注意 ──────────────────────────────────────────────────────────
#   * 起動は llama-swap 経由のみ。手動で `docker run --name basalt` すると
#     llama-swap の台帳に見えないので、他モデル要求時の swap (cmdStop) が
#     効かず、VRAM/RAM を握ったままになる (16GB では Strata と共存不可)。
#     → 切替が壊れたらまず `docker ps` で素の basalt コンテナを確認。
#   * swap 時に llama-swap は evict 対象を stop してから target を起動する
#     (doSwap)。basalt の SIGTERM 停止は実測 <1s なので unloadTimeout 150 で余裕。
#   * Flash-Next は experts を VRAM cache / page-lock RAM / SSD の3層に置く。
#     resident-budget-gib を数値で固定すると、その値が起動時の max を超えた時点で
#     engine が fatal 落ちする (error: --resident-budget-gib 35.0 too high: … max 34.4)。
#     llama-swap 側は "upstream process exited unexpectedly" として 503 を返すだけなので
#     原因が分かりにくい。max は直前に読んだ file cache 等で動く (この筐体で
#     idle 時 37.1 / swap 直後 34.4) → config では **auto に任せる**。
#     参考: auto 配置だと hit 68% / decode 80 tok/s、固定 37 + expert-profile-save で
#     hit 87% / ~146 tok/s。profile 保存は効果があるので残す。
#     配置の学習中 (起動直後の初回) は 10 tok/s 程度 — basalt 自身も「再起動直後
#     の round はベンチから外せ」と書いている。
#   * 実測スイープ (swift pack、排他、client 3 回目 / engine / expert cache hit):
#       ctx 262144 + slots 既定(64) + reserve 700 : 147.5 / 141.8 / 88.2%
#       ctx 262144 + max-running 4  + reserve 700 : 154.1 / 147.7 / 89.7%
#       ctx 131072 + max-running 4  + reserve 300 : 163.0 / 156.1 / 91.2%
#     IQ2_S pack  adopt 後 (mr4 / reserve 256 / ctx 131072):
#       214.7 / 204.2 / 92.1%  (experts 42.77 GiB: VRAM 9.0 + RAM 33.8 + SSD 0.0)
#     pack による差 (mr4 / ctx 131072 / reserve 256):
#       IQ3_XXS experts 52.15 GiB → SSD 4.4 GiB  → 152.0 tok/s  hit 90.5%
#       公式   experts 46.84 GiB → SSD 0.0 GiB  → 177.5 tok/s  hit 92.4%
#       IQ2_S  experts 42.77 GiB → SSD 0.0 GiB  → 204.2 tok/s  hit 92.1%  ← 採用
#     IQ2_XS は engine が起動しない: per_layer_token_embd.weight が Q4_0 で不受理
#     (受理: IQ4_NL / Q5_0 / Q5_1 / Q8_0 / BF16 / EXL3R)。IQ2_S・IQ2_M は IQ4_NL
#       ctx  65536 + max-running 4  + reserve 300 : 161.1 / 153.5 / 91.1%  (頭打ち)
#     KV スロット (64 × 262144 = 7.04 GiB、うち 6.93 GiB が expert cache の枠) が
#     効くので max-running と max-context を切る。同一モデルの Strata 版
#     (GSQ-RCO IQ3_XXS) は 148.0 / 146.8 / hit 94.7% なので、この設定なら速い。
#   * CPU に AVX-512 が無い (Ryzen 7 5700X) と起動毎に "the expert kernels run on
#     AVX-2" 警告。CPU 側 expert 演算が頭打ちになる (リファレンスは AVX-VNNI 機)。
#   * experts は page-lock される → swap/zram は当てにできない。ram-reserve-mib
#     を明示。コンテナの memlock 無制限が必須 (--ulimit memlock=-1:-1)。
#   * Basalt load 中に Strata が 45GB 確保したままだと RAM 不足。llama-swap は
#     リクエスト時に他モデルを unload するので通常は問題なし。
#   * suspend 前: 既存の llama-swap-pre-sleep (llama/default.nix) が /api/models/unload を
#     呼ぶ → この basalt コンテナも docker stop で止まる (追加作業なし)。
{ pkgs, lib, ... }:
let
  docker = lib.getExe' pkgs.docker "docker";
  basalt-key = "passwordpassword";
  basalt-version = "0.11.0";
  basalt-image-name = "basalt:${basalt-version}";
  proxy-port = 18082;
  container-port = 18083;
  pack-file = "Qwen3.8-FN-UD-IQ3_XXS.basalt";
  # GGUF をそのままは読めない。tools/convert/convert.py で pack 化したものを使う
  pack-file-swift = "Swift-1.5-Qwen3.8-FN-IQ2_S.basalt";
  models-dir = "/var/lib/llama/models"; # llama/default.nix の GGUF と同じ場所

  # 両モデルが同一のコンテナ名 basalt / 同一 port を共有する (llama-swap が swap 時に止める)
  basaltCmd = dataDir: ''
    ${docker} run
      --rm
      --name basalt
      --device=nvidia.com/gpu=all
      -p 127.0.0.1:${toString container-port}:8080
      --ulimit memlock=-1:-1
      --shm-size 2g
      --stop-timeout 120
      -v ${dataDir}:/data
      -v ${models-dir}:/models:ro
      ${basalt-image-name}
      --api-key ${basalt-key}
  '';

  # リリースの prebuilt archive を展開するだけ (nvcc ビルド無し)
  # basalt の needs: libcudart.so.13 libcublas.so.13 libcublasLt.so.13
  #                  libstdc++.so.6 (>= GLIBCXX_3.4.32) libm libgcc_s libc
  basalt-tar = pkgs.fetchurl {
    url = "https://github.com/jesdga95/basalt/releases/download/v${basalt-version}/basalt-v${basalt-version}-linux-x64.tar.gz";
    sha256 = "sha256-OTJQ0MIOd+ZIZ/se3BG5cD1dMdTqEpNDtQAHBRWFT9w=";
  };
  basalt-tree =
    pkgs.runCommand "basalt-tree"
      {
        nativeBuildInputs = [
          pkgs.gnutar
          pkgs.gzip
        ];
      }
      ''
        mkdir -p $out
        tar xzf ${basalt-tar} -C $out --strip-components=1
        # bin/basalt serve は "<install root>/.venv/bin/python" をサーバーに使う
        mkdir -p $out/.venv/bin
        ln -s ${pkgs.python312}/bin/python3.12 $out/.venv/bin/python
      '';
  # Tests are not needed in the runtime image. In particular, their dependencies
  # can include packages that do not support Python 3.12 (tqdm -> dask -> sphinx).
  # pypdf also puts its documentation dependencies in nativeBuildInputs, so remove
  # those explicitly instead of evaluating them for this Python version.
  basalt-py = pkgs.python312.withPackages (ps: [
    ps.numpy
    ps.jinja2
    ps.markupsafe
    ps.regex
    ps.pyyaml
    (ps.tqdm.overridePythonAttrs (_: {
      doCheck = false;
    }))
    ps.pillow
    (ps.pypdf.overridePythonAttrs (_: {
      doCheck = false;
      nativeBuildInputs = [ ];
      outputs = [ "out" ];
    }))
    ps.psutil
  ]);
  basalt-rt = pkgs.symlinkJoin {
    name = "basalt-runtime";
    paths = [
      pkgs.cudaPackages.cuda_cudart
      pkgs.cudaPackages.libcublas
      pkgs.stdenv.cc.cc.lib # libstdc++ + libgcc_s
      pkgs.gcc13.libcxx # アーカイブのビルド環境 (GCC 13) に合わせる
      pkgs.glibc
      pkgs.ffmpeg_7 # 映像入力 (--vision) を使う場合のみ
    ];
  };
  # NVIDIA driver のマウント先 (nvidia-container-toolkit: CDI/Mounts)。
  # v0.9 系は serve 起動時に NVML と CUDA driver を glibc 標準探索で読み込む
  # ようになったので、CUDA の store path だけで無くこれらのディレクトリも LD に足す。
  nvidia-mount-dirs = "/usr/local/nvidia/lib64:/usr/local/nvidia/lib";
  # アーカイブの binary は /lib64/ld-linux-x86-64.so.2 を interpreter に持つ
  basalt-image = pkgs.dockerTools.streamLayeredImage {
    name = "basalt";
    tag = basalt-version;
    contents = [
      basalt-tree
      basalt-rt
      basalt-py
      pkgs.python312
      pkgs.coreutils
    ];
    extraCommands = ''
      mkdir -p data models
    '';
    config = {
      Env = [
        "PATH=${basalt-tree}/bin:/bin" # streamLayeredImage は中身を store path に置く
        "HOME=/data"
        "PYTHONPATH=${basalt-py}/lib/python3.12/site-packages"
        "LD_LIBRARY_PATH=${
          lib.makeLibraryPath [
            pkgs.cudaPackages.cuda_cudart
            pkgs.cudaPackages.libcublas
            pkgs.gcc13.libcxx
            pkgs.stdenv.cc.cc.lib
            pkgs.glibc
            pkgs.ffmpeg_7
          ]
        }:${nvidia-mount-dirs}"
      ];
      Entrypoint = [
        "${basalt-tree}/bin/basalt"
        "serve"
        "--config"
        "/data/basalt_config.json"
        "--host"
        "0.0.0.0"
      ];
      ExposedPorts = {
        "8080/tcp" = { };
      };
    };
  };
in
{
  # ── イメージ: archive 展開済みイメージを docker load (数十秒) ─────────
  systemd.services."basalt-image" = {
    description = "Load the basalt:${basalt-version} image from the release archive (manual: systemctl start basalt-image)";
    wantedBy = [ ];
    after = [ "docker.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = false;
    };
    script = ''
      if ${docker} image inspect ${basalt-image-name} >/dev/null 2>&1; then
        echo "${basalt-image-name} already loaded"
      else
        ${basalt-image} | ${docker} load
      fi
    '';
  };

  # ── /basalt-data/config の作成と config の設置 (宣言的に保持) ────────
  systemd.services."basalt-init" = {
    description = "Install /basalt-data/config/basalt_config.json";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      mkdir -p /basalt-data/config /basalt-data/config-swift /basalt-data/config-mistral
      # HOME=/data: engine log と conversation disk tier がここに書かれる
      chmod 0777 /basalt-data/config /basalt-data/config-swift /basalt-data/config-mistral
      install -m 0644 ${./basalt-config.json} /basalt-data/config/basalt_config.json
      install -m 0644 ${./basalt-config-swift.json} /basalt-data/config-swift/basalt_config.json
      install -m 0644 ${./basalt-config-mistral.json} /basalt-data/config-mistral/basalt_config.json
      # models は llama/default.nix と同じ /var/lib/llama/models (読み取りでマウント)
      for f in ${pack-file} ${pack-file-swift}; do
        ls ${models-dir}/"$f" >/dev/null 2>&1 || echo "pack not found: ${models-dir}/$f"
      done
    '';
  };

  # ── llama-swap の一モデルとして (Strata 版と同型) ───────────────────
  services.llama-swap.settings.models."qwen3.8-flash-next:125b-a6b-basalt" = {
    # hf download jesdga/Qwen3.8-Flash-Next-Basalt Qwen3.8-FN-UD-IQ3_XXS.basalt --local-dir /var/lib/llama/models --dry-run
    cmd = basaltCmd "/basalt-data/config";
    # Basalt のルーターは model 名が alias と一致しないと 404 を返す
    proxyModelName = "qwen3.8-flash-next:125b-a6b-basalt";
    proxy = "http://127.0.0.1:${toString proxy-port}";
    cmdStop = "${docker} stop --timeout 120 basalt";
    unloadTimeout = 150;
    # 無活動時 RAM 40GB / VRAM 12GB を速めに返す (globalTTL 300 より短く)
    ttl = 180;
    aliases = [ "qwen3.8-basalt" ];
  };

  services.llama-swap.settings.models."mistral-5-nano:95b-a7b" = {
    # RAM expert を page-lock しつつ SSD オフロードを抑えるため、
    # reserve は 3 GiB にしています。
    # hf download jesdga/Mistral-5-Nano-Basalt Mistral-5-Nano-Preview-MXFP4.basalt --local-dir /var/lib/llama/models --dry-run
    cmd = basaltCmd "/basalt-data/config-mistral";
    proxyModelName = "mistral-5-nano:95b-a7b";
    proxy = "http://127.0.0.1:${toString proxy-port}";
    cmdStop = "${docker} stop --timeout 120 basalt";
    unloadTimeout = 150;
    # 無活動時 RAM 40GB / VRAM 12GB を速めに返す (globalTTL 300 より短く)
    ttl = 180;
    aliases = [
      "mistral-5-nano"
      "nemochonk"
    ];
  };

  services.llama-swap.settings.models."swift1.5-flash-next:125b-a6b-basalt" = {
    # pack 化には元 GGUF が必要 (72.5 GiB、mmproj は上の Qwen3.8 pack と同じファイル):
    #   hf download ukisai/Swift-1.5-Qwen3.8-Flash-Next-GGUF --include "IQ2_S/*" \
    #     --local-dir /var/lib/llama/models
    #   docker run --rm --entrypoint python --shm-size 8g \
    #     -v /var/lib/llama/models:/models -v ~/basalt-v${basalt-version}/tools:/tools \
    #     basalt:${basalt-version} /tools/convert/convert.py --gguf /models/IQ2_S/Swift-1.5-Qwen3.8-FN-IQ2_S-00001-of-00002.gguf \
    #       --sections-from /models/Qwen3.8-FN-UD-IQ3_XXS.basalt \
    #       --out /models/Swift-1.5-Qwen3.8-FN-IQ2_S.basalt --compat-bf16 --force
    #   → 18 sections 76.1 GiB / 522 s (verify_pack.py exit 0)
    # quant 選び: expert が gu=IQ2_S + d=IQ4_NL (42.77 GiB) で全文 resident、
    #   per_layer_token_embd.weight が IQ4_NL (engine が受理)。IQ2_XS / IQ2_XXS / Q2_K /
    #   Q3_K_S / IQ1_* は PLE が Q4_0 なので engine が起動を拒否する。
    # 元 GGUF の expert 型を見るには (shard1 の先頭 16 MiB だけ読む): tools/ は不要
    # --sections-from が drafter (mtp/*) と vision projector と chat template を供給する。
    # GGUF 側に MTP テンサが無いので drafter はこれしか方法が無い。
    # hc (hyper-connection) 行が IQ3_XXS / IQ4_NL で入っているので --compat-bf16 必須
    # (engine は hc を BF16 で読む)。
    cmd = basaltCmd "/basalt-data/config-swift";
    proxyModelName = "swift1.5-flash-next:125b-a6b-basalt";
    proxy = "http://127.0.0.1:${toString proxy-port}";
    cmdStop = "${docker} stop --timeout 120 basalt";
    unloadTimeout = 150;
    ttl = 180;
    aliases = [ "swift1.5-basalt" ];
  };

  services.nginx.virtualHosts."127.0.0.1:${toString proxy-port}" = {
    # basalt からの通信はすべて許可する (通信制御は llama-swap 側の責任)
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString container-port}";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Authorization "Bearer ${basalt-key}";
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
