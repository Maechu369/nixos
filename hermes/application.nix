# OpenClaw アプリドメイン: gateway サービス, 実行環境 (パッケージ/ポート), データ領域ユーザー。
{ pkgs, lib, ... }:

let
  openclaw-pkg = import ./openclaw.nix { inherit pkgs; };
  openclaw = lib.getExe' openclaw-pkg "openclaw";
in
{
  # openclaw 自体が insecure package のため、microVM に隔離して許容する (詳細は README とルートモジュール参照)。
  nixpkgs.config.permittedInsecurePackages = [
    "openclaw-2026.10.5"
  ];

  environment.systemPackages = [
    openclaw-pkg
    pkgs.nodejs_22 # gateway のランタイム (node)
  ];

  networking.firewall.allowedTCPPorts = [
    18789 # OpenClaw Gateway API
  ];

  users.users.openclaw = {
    isSystemUser = true;
    group = "openclaw";
  };
  users.groups."openclaw" = { };

  systemd.services."openclaw" = {
    description = "OpenClaw Gateway";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    environment = {
      NODE_ENV = "production";
      HOME = "/home/openclaw";
      OPENCLAW_DEBUG = "1";
      # ローカルの X display :1 へ直接接続 (スクショ・入力)。x-vnc サービスが -ac で起動するため cookie なしでアクセス可。
      DISPLAY = ":1";
      PATH = lib.mkForce (
        lib.makeBinPath (
          with pkgs;
          [
            nodejs_22
            coreutils
            findutils
            gnugrep
            gnused
            systemd
            # デスクトップ操作用ツール (:1 へ接続して使用)
            xdotool
            scrot
            xclip
            # GUI browser CLI (headful on :1; headless via --headless too)
            chromium
          ]
        )
      );
    };
    serviceConfig = {
      Type = "simple";
      ExecStart = "${openclaw} gateway";
      WorkingDirectory = openclaw-pkg;
      KillMode = "control-group";
      KillSignal = "SIGTERM";
      TimeoutStopSec = 15;
      Restart = "always";
      RestartSec = 15;
      User = "openclaw";
      Group = "openclaw";
      StateDirectory = "openclaw";
      RuntimeDirectory = "openclaw";
      NoNewPrivileges = true;
      PrivateTmp = true;
    };
  };
}
