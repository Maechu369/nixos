{ pkgs, lib, ... }:
let
  mac = "02:00:00:00:00:01";
  openclaw-pkg = import ./openclaw.nix { inherit pkgs; };
  # openclaw-pkg = pkgs.openclaw;
  openclaw = lib.getExe' openclaw-pkg "openclaw";
in
{
  imports = [ ../component/locale.nix ];
  networking.hostName = "openclaw";
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
  # openclaw 自体が insecure package のため、microVM に隔離して許容する。
  # 隔離の対象はワークロード (openclaw) 側で、VM は mypc 配下の信頼として扱う。
  # mypc が侵入された場合は VM も失う前提とし、VM 側の root SSH を緩めに置いている。
  nixpkgs.config.permittedInsecurePackages = [
    "openclaw-2026.10.5"
  ];
  environment.systemPackages = with pkgs; [
    openclaw-pkg
    nodejs_22
    # デスクトップ (TigerVNC の RFB 内蔵 X server, :1) を使うためのツール群。
    # agent は DISPLAY=:1 に直接接続してスクショ・入力を行う。
    tigervnc # bin/Xvnc / vncpasswd (システムサービスが使用)
    xdotool # 合成キー入力
    scrot # スクリーンショット
    xclip # クリップボード連携
    xkeyboard_config # XKB 配列データ (/run/current-system/sw/share/X11/xkb)
    openbox # WM (x-session サービスが使用)
    python3Packages.websockify # noVNC プロキシ (:6080)
    novnc # noVNC の Web アセット
  ];
  users.users."root" = {
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFbkbVhapmW864se06Wk+IWzm5XmfsP0nohg0MVX9b1i openpgp:0x67DC50BF"
    ];
  };
  systemd.network = {
    enable = true;
    networks."30-lan0" = {
      matchConfig.MACAddress = mac;
      networkConfig = {
        Address = [ "192.168.65.2/24" ];
        Gateway = "192.168.65.1";
        DHCP = "no";
      };
    };
  };
  boot.kernelModules = [ "overlay" ];
  microvm = {
    writableStoreOverlay = "/var/lib/volumes/openclaw/nix-store.img";
    volumes = [
      {
        autoCreate = true;
        mountPoint = "/var/lib";
        image = "/var/lib/volumes/openclaw/var-lib.img";
        size = 1024;
      }
      {
        autoCreate = true;
        mountPoint = "/home/openclaw";
        image = "/var/lib/volumes/openclaw/home.img";
        size = 8191;
      }
    ];
    interfaces = [
      {
        type = "tap";
        id = "vm-openclaw";
        inherit mac;
      }
    ];
    vcpu = 4;

    # デスクトップスタック (Xvnc ソフトウェアレンダリング + ブラウザ)
    # は RAM・CPU を多く消費するため、元の 4GB/1core から増量。
    mem = 8192;
    hypervisor = "qemu";
  };
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      22
      18789
      # デスクトップ共有 (x-vnc サービス)。tap ネットワークからの閲覧のみ。
      5901 # 生 VNC リモート接続 (human)
      6080 # noVNC リモート接続 (Web UI で閲覧可)
    ];
  };
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      # 上記の入れ子信頼の方針で root ログインを許可する。鍵のみ (PasswordAuthentication = false)。
      PermitRootLogin = "yes";
    };
    hostKeys = [
      {
        path = "/var/lib/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
  };
  systemd.services."openclaw" = {
    enable = true;
    description = "OpenClaw Gateway";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    environment = {
      NODE_ENV = "production";
      HOME = "/home/openclaw";
      OPENCLAW_DEBUG = "1";
      # ローカルの X display :1 へ直接接続 (スクショ・入力)。
      # x-vnc サービスが -ac で起動するため cookie なしでアクセス可。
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
      # ProtectSystem = "strict";
      # BindPaths = [ "/home/openclaw" ];
      # ProtectHome = true;
      NoNewPrivileges = true;
      PrivateTmp = true;
    };
  };
  users.users.openclaw = {
    isSystemUser = true;
    group = "openclaw";
  };
  users.groups."openclaw" = { };
  # ── openclaw に閲覧・操作させるデスクトップ (ソフトウェアレンダリング) ──
  # microVM には PCI グラフィクスデバイスも KMS も無いため、TigerVNC の
  # Xvnc (RFB サーバー内蔵の X server) をディスプレイとして起動する。
  # agent は DISPLAY=:1 に直接接続してスクショと入力を行う。
  # 人間向けの閲覧は同じ display に VNC (:5901) と noVNC (:6080)。
  # (NixOS 26.05 から opengl 表記が小文字揃えに統一されたため)
  hardware.opengl = {
    enable = true;
    driSupport32Bit = false;
  };

  systemd.services.x-vnc = {
    description = "X display :1 with built-in VNC (TigerVNC Xvnc)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      # 初回のみ VNC パスワード ("openclaw") を自動生成する。
      # 生 VNC は firewall で許可した VM 内セグメントからのみ到達可。
      ExecStartPre = pkgs.writeShellScript "x-vnc-init" ''
        mkdir -p /root/.vnc
        if [ ! -e /root/.vnc/passwd ]; then
          printf 'openclaw\nopenclaw' \
            | ${pkgs.tigervnc}/bin/vncpasswd -f > /root/.vnc/passwd
          chmod 600 /root/.vnc/passwd
        fi
      '';
      # -ac: X クライアントへのアクセス制御を無効化。
      # openclaw ユーザーが cookie なしで :1 に接続できる (同一 VM 内のみ)。
      ExecStart = "${pkgs.tigervnc}/bin/Xvnc :1 -geometry 1920x1080 -depth 24 -rfbauth /root/.vnc/passwd -ac";
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.x-session = {
    description = "Openbox session on display :1";
    after = [ "x-vnc.service" ];
    wants = [ "x-vnc.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = pkgs.writeShellScript "x-session-start" ''
        export DISPLAY=:1 LIBGL_ALWAYS_SOFTWARE=1
        # 日本語配列を XKB に読み込み、DPMS/スクリーンセーバ (VNC で
        # 黒画面になる) を無効化してから WM を起動する。
        ${pkgs.xkeyboard_config}/bin/setxkbmap -layout us,jp >/dev/null 2>&1 || true
        ${pkgs.xset}/bin/xset s noblank -dpms >/dev/null 2>&1 || true
        exec ${pkgs.openbox}/bin/openbox
      '';
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.novnc-web = {
    description = "noVNC websocket proxy (:6080 -> localhost:5901)";
    after = [
      "network-online.target"
      "x-vnc.service"
    ];
    wants = [ "x-vnc.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = pkgs.writeShellScript "novnc-web-start" ''
        html=$(find /run/current-system/sw/share -maxdepth 2 -name vnc.html | head -n1)
        if [ -z "$html" ]; then
          echo "noVNC web assets not found" >&2
          exit 1
        fi
        exec ${pkgs.python3Packages.websockify}/bin/websockify \
          --web="$(dirname "$html")" 6080 localhost:5901
      '';
      Restart = "always";
      RestartSec = 5;
    };
  };

  system.stateVersion = "26.11";
}
