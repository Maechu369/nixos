# GUI (ディスプレイ :1) ドメイン: Xvnc (TigerVNC 内蔵 RFB), Openbox セッション, VNC/noVNC。
# microVM には PCI グラフィクスデバイスも KMS も無いため全面ソフトウェアレンダリング (:1)。
{ pkgs, lib, ... }:

let
in
{
  # Xvnc 用: ソフトウェア GL 実装 (llvmpipe/llvmpipe-swast, driSupport32Bit 改名先 enable32bit) と glx クライアント設定のため graphics を有効化し software GL を使用する。
  hardware.graphics = {
    enable = true;
    enable32Bit = false;
  };

  networking.firewall.allowedTCPPorts = [
    5901 # VNC (x-vnc.service, 初期パスワードは /root/.vnc/passwd に自動生成)
    6080 # noVNC (novnc-web.service の Web UI)
  ];

  environment.systemPackages = with pkgs; [
    tigervnc # bin/Xvnc / vncpasswd (システムサービスが使用)
    xdotool # 合成キー入力
    scrot # スクリーンショット
    xclip # クリップボード連携
    xkeyboard_config # XKB 配列データ (/run/current-system/sw/share/X11/xkb)
    openbox # WM (x-session サービスが使用)
    python3Packages.websockify # noVNC プロキシ (:6080)
    chromium # GUI browser (systemd service "chromium-browser", software GL flags)
    novnc # noVNC の Web アセット
  ];

  systemd.services.x-vnc = {
    description = "X display :1 with built-in VNC (TigerVNC Xvnc)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      # 初回のみ VNC パスワード ("openclaw") を自動生成する。生 VNC は firewall で許可された VM 内セグメントからのみ到達可。
      ExecStartPre = pkgs.writeShellScript "x-vnc-init" ''
                mkdir -p /root/.vnc
                if [ ! -e /root/.vnc/passwd ]; then
                  printf 'openclaw
        openclaw'             | ${pkgs.tigervnc}/bin/vncpasswd -f > /root/.vnc/passwd
                  chmod 600 /root/.vnc/passwd
                fi
      '';
      # -ac: X クライアントへのアクセス制御を無効化。openclaw ユーザーが cookie なしで :1 に接続できる (同一 VM 内のみ)。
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
        # 日本語配列を XKB に読み込み、DPMS/スクリーンセーバ (VNC で黒画面になる) を無効化してから WM を起動する。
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
    after = [ "x-vnc.service" ];
    wants = [ "x-vnc.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = pkgs.writeShellScript "novnc-web-start" ''
        # noVNC の Web アセットの場所を runtime に探す (/run/current-system 配下)
        html=$(find /run/current-system/sw/share -maxdepth 2 -name vnc.html | head -n1)
        if [ -z "$html" ]; then
          echo "noVNC web assets not found" >&2
          exit 1
        fi
        exec ${pkgs.python3Packages.websockify}/bin/websockify           --web="$(dirname "$html")" 6080 localhost:5901
      '';
      Restart = "always";
      RestartSec = 5;
    };
  };
  # GUI ドメイン: Chromium ブラウザを常時起動ではなく手動起動の systemd サービスとして追加 (display :1)。
  systemd.services.chromium-browser = {
    description = "Chromium desktop browser (manual start: systemctl start chromium-browser) on display :1";
    after = [ "x-session.service" ];
    wants = [ "x-session.service" ];

    environment.DISPLAY = ":1";
    serviceConfig = {
      # GUI 起動 (VNC 経由で人間もクリック・タイピング可)。初回 profile なし警告は --no-first-run で無音化。
      ExecStart =
        "${pkgs.chromium}/bin/chromium-browser "
        + "--no-sandbox --disable-dev-shm-usage --use-gl=angle "
        + "--use-angle=swiftshader --start-maximized about:blank";
      User = "openclaw"; # openclaw ユーザーの ~/.config に永続プロファイルを作成 (VM 内のみ安全)
      Restart = "always";
      RestartSec = 10;
    };
  };
}
