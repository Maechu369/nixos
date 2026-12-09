{
  pkgs,
  lib,
  ip,
  ...
}:
let
  llama-server = lib.getExe' pkgs.llama-cpp-cuda "llama-server";
  domain = "llama.home.arpa";
  port = 8081;
in
{
  imports = [
    ./basalt.nix
    ./comfyui.nix
    ./strata.nix
  ];

  hardware.nvidia-container-toolkit = {
    enable = true;
  };
  systemd.services."llama-swap".serviceConfig = {
    Group = "docker";
  };

  # llama-swap has no sleep awareness: hook systemd's pre-sleep slot
  # (systemd.special, sleep.target) and unload every model there.
  # sleep.target waits for this unit, so suspend is delayed by the unload:
  # the strata containers take up to unloadTimeout (150s) via
  # `docker stop --timeout 120`.
  systemd.services."llama-swap-pre-sleep" = {
    description = "Unload llama-swap models before suspend";
    wantedBy = [ "sleep.target" ];
    before = [ "sleep.target" ];
    after = [ "llama-swap.service" ];
    serviceConfig = {
      Type = "oneshot";
      # Must exceed the curl --max-time below: a systemd timeout would kill
      # the unload mid-flight and let suspend race the model teardown.
      TimeoutSec = 200;
    };
    # `|| true`: llama-swap down must not fail the unit, a failed unit
    # ordered before sleep.target aborts the suspend.
    script = ''
      ${pkgs.curl}/bin/curl --silent --show-error --max-time 180 \
        -X POST http://127.0.0.1:${toString port}/api/models/unload || true
    '';
  };
  services.llama-swap = {
    enable = true;
    listenAddress = "0.0.0.0";
    openFirewall = false;
    inherit port;
    settings = {
      healthCheckTimeout = 600;
      models = {
        "ornith1.5:35b-a3b" = {
          # hf download ornith-ai/Ornith-1.5-35B-A3B-GGUF Ornith-1.5-35B-Q4_K_M.gguf --local-dir . --dry-run
          cmd = ''
            ${llama-server}
              --port ''${PORT}
              -m /var/lib/llama/models/Ornith-1.5-35B-Q4_K_M.gguf
              -ngl 999
              -ot "blk\.(0|1|2|3|4|5|6|7|8|9|10|11|12|13|14|15|16|17)\.ffn_.*_exps\.=CUDA0,exps=CPU" \
              -c 131072
              --flash-attn on
              --cache-type-k q8_0
              --cache-type-v q8_0
              --jinja
              --spec-type ngram-simple --spec-draft-n-max 64
              --no-webui
          '';
          aliases = [ "ornith1.5" ];
        };
        "qwen3.6:35b-a3b" = {
          # hf download unsloth/Qwen3.6-35B-A3B-GGUF Qwen3.6-35B-A3B-UD-Q4_K_M.gguf --local-dir . --dry-run
          cmd = ''
            ${llama-server}
              --port ''${PORT}
              -m /var/lib/llama/models/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf
              -ngl 999
              -ot "blk\.(0|1|2|3|4|5|6|7|8|9|10|11|12|13|14|15|16|17)\.ffn_.*_exps\.=CUDA0,exps=CPU" \
              -c 131072
              --flash-attn on
              --cache-type-k q8_0
              --cache-type-v q8_0
              --jinja
              --spec-type ngram-simple --spec-draft-n-max 64
              --no-webui
          '';
          aliases = [ "qwen3.6" ];
        };
        "qwen3.5:4b" = {
          # hf download unsloth/Qwen3.5-4B-GGUF Qwen3.5-4B-Q4_K_M.gguf --local-dir . --dry-run
          cmd = ''
            ${llama-server}
              --port ''${PORT}
              -m /var/lib/llama/models/Qwen3.5-4B-Q4_K_M.gguf
              -ngl 999
              -c 65536
              --flash-attn on
              --cache-type-k q8_0
              --cache-type-v q8_0
              --jinja
              --spec-type ngram-simple --spec-draft-n-max 64
              --no-webui
          '';
          aliases = [ "qwen3.5" ];
        };
        "qwen2.5-coder:14b" = {
          # hf download Qwen/Qwen2.5-Coder-14B-Instruct-GGUF qwen2.5-coder-14b-instruct-q4_k_m.gguf --local-dir . --dry-run
          cmd = ''
            ${llama-server}
              --port ''${PORT}
              -m /var/lib/llama/models/qwen2.5-coder-14b-instruct-q4_k_m.gguf
              -ngl 999
              -c 32768
              --flash-attn on
              --cache-type-k q8_0
              --cache-type-v q8_0
              --jinja
              --spec-type ngram-simple --spec-draft-n-max 64
              --no-webui
          '';
          aliases = [ "qwen2.5-coder" ];
        };
        "qwen2.5-coder:3b" = {
          # hf download Qwen/Qwen2.5-Coder-3B-Instruct-GGUF qwen2.5-coder-3b-instruct-q4_k_m.gguf --local-dir . --dry-run
          cmd = ''
            ${llama-server}
              --port ''${PORT}
              -m /var/lib/llama/models/qwen2.5-coder-3b-instruct-q4_k_m.gguf
              -ngl 999
              -c 32768
              --flash-attn on
              --cache-type-k q8_0
              --cache-type-v q8_0
              --jinja
              --spec-type ngram-simple --spec-draft-n-max 64
              --no-webui
          '';
          aliases = [ "qwen2.5-coder:3b" ];
        };
        "gemma4:12b" = {
          # hf download unsloth/gemma-4-12b-it-GGUF gemma-4-12b-it-Q4_K_M.gguf --local-dir . --dry-run
          cmd = ''
            ${llama-server}
              --port ''${PORT}
              -m /var/lib/llama/models/gemma-4-12b-it-Q4_K_M.gguf
              -ngl 999
              -c 131072
              --flash-attn on
              --cache-type-k q8_0
              --cache-type-v q8_0
              --jinja
              --spec-type ngram-simple --spec-draft-n-max 64
              --no-webui
          '';
          aliases = [ "gemma4:12b" ];
        };
      };
    };
  };
  networking.firewall.extraInputRules = ''
    ip saddr { 192.168.65.0/24 } tcp dport ${toString port} accept
  '';
  services.nginx.virtualHosts."llama.home.arpa" = {
    forceSSL = true;
    useACMEHost = domain;
    locations."/" = {
      proxyPass = "http://localhost:${toString port}";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        allow ${ip.tailscale-mypc}/32;
        allow ${ip.mypc}/32;
        allow 192.168.65.2/32;
        allow ${ip.letsnote}/32;
        deny all;
      '';
    };
    listen = [
      {
        addr = "0.0.0.0";
        port = 443;
        ssl = true;
      }
      {
        addr = "0.0.0.0";
        port = 80;
      }
    ];
  };
  security.acme.certs."${domain}" = {
    server = "https://step-ca.home.arpa:9000/acme/acme/directory";
    webroot = "/var/lib/acme/acme-challenge";
    group = "nginx";
  };
}
