{
  pkgs,
  username,
  config,
  ...
}:
let
  # 完了通知の配送先 (tmux の window-renamed フックと pi の tmux-status 拡張が呼ぶ):
  #   デスクトップ ... notify-send (見ていない窓だけ)
  #   スマホ       ... Discord incoming webhook (pi の 1 ターン完了だけ)
  # URL は実行時に /run/secrets/discord-webhook から読む (sops-nix が 0400 でデコード、
  # mypc/pi/notify.nix)。このスクリプトは store 内で world-readable なので URL を書かない。
  # 第 5 引数 (呼び出し側が決める): "pi" = pi の完了 / "rename" = 窓名変化 (ビルド等の検知)
  # 検証用: PI_NOTIFY_SECRET / PI_NOTIFY_STATE / PI_NOTIFY_DEBOUNCE で差し替え可。
  notifyScript = pkgs.writeShellScript "tmux-notify" ''
    set -u
    CURL=${pkgs.lib.getExe pkgs.curl}
    JQ=${pkgs.lib.getExe pkgs.jq}
    NOTIFY_SEND=${pkgs.lib.getExe' pkgs.libnotify "notify-send"}
    PATH=${pkgs.coreutils}/bin:$PATH
    SECRET=''${PI_NOTIFY_SECRET:-/run/secrets/discord-webhook}
    STATE=''${PI_NOTIFY_STATE:-''${XDG_STATE_HOME:-$HOME/.local/state}/tmux-notify}
    DEBOUNCE=''${PI_NOTIFY_DEBOUNCE:-10}

    SESSION_ID="$1" WINDOW_ID="$2" WINDOW_NAME="$3" WINDOW_ACTIVE=''${4:-1} KIND=''${5:-rename} SESSION_ATTACHED=''${6:-1}
    MSG="Finish Process: [''${SESSION_ID}]:''${WINDOW_ID} to ''${WINDOW_NAME}"
    mkdir -p "$STATE"

    # 見ていない場所だけ通知する:
    #   window_active=0      ... 窓がそのセッションのカレント窓でない
    #   session_attached=0   ... そのセッションに誰も接続していない
    # #{window_active} は「画面に出ているか」ではなく「そのセッションのカレント窓か」で、
    # 未接続セッションのカレント窓は 1 になる (実測)。片方では取りこぼす。
    if [ "$WINDOW_ACTIVE" = "0" ] || [ "$SESSION_ATTACHED" = "0" ]; then
      "$NOTIFY_SEND" -i dialog-information -a tmux "$MSG" >/dev/null 2>&1 || :

      # スマホ: pi の完了だけ。10 秒集約で複数セッションの連発を 1 通に潰す
      # (Discord webhook は約 30 通/60 秒、チャネル共通で 5 通/5 秒)。
      if [ "$KIND" = "pi" ]; then
        now=$(date +%s)
        last=$(cat "$STATE/last" 2>/dev/null || echo 0)
        if [ $((now - last)) -ge "$DEBOUNCE" ] && [ -r "$SECRET" ]; then
          echo "$now" > "$STATE/last"
          URL=$(tr -d ' \n' < "$SECRET")
          if [ -n "$URL" ]; then
            "$JQ" -n --arg t "$MSG" '{username: "mypc", content: $t}' \
              | "$CURL" -m 5 -fsS -o /dev/null -H 'Content-Type: application/json' -d @- "$URL" \
              2>>"$STATE/log" \
              || echo "$(date -Is) discord send failed [''$SESSION_ID:''$WINDOW_ID] ''$WINDOW_NAME" >> "$STATE/log"
          fi
        fi
      fi
    fi
  '';
in
{
  xdg.enable = true;
  xdg.configFile."tmux/notify.sh".source = notifyScript;
  imports = [
    ./git.nix
    ./zsh
    ./starship
    ./tmux
    ./nixvim
    ./gpg.nix
    ./fzf.nix
    ./eza.nix
  ];
  home = {
    homeDirectory = "/home/${username}";
    stateVersion = "25.05";
    file = {
      "bin" = {
        source = ./bin;
        recursive = true;
      };
    };
    packages = with pkgs; [
      wget
      procs
      fastfetch
      fd
      libgcc
      libinput
      usbutils
      pciutils
      trash-cli
      hydra-check
      nixfmt
      ripgrep
      nmon
      pinentry-qt
      unixtools.xxd
      qrrs
      nmap
      dig
      python313Packages.python
      python313Packages.numpy
      python313Packages.matplotlib
      bat
      emacs
      sc-im
      systemd-manager-tui
      tea
      direnv
      pnpm
      nodejs
    ];
  };
  programs = {
    home-manager.enable = true;
    delta = {
      enable = true;
    };
    ripgrep = {
      enable = true;
    };
    password-store = {
      enable = true;
      settings.PASSWORD_STORE_DIR = "${config.xdg.dataHome}/password-store";
    };
  };
  systemd.user = {
    services."trash-empty" = {
      Unit = {
        Description = "Trash empty items which trashed later than a month.";
      };
      Service = {
        ExecStart = "${pkgs.trash-cli}/bin/trash-empty -f 31";
      };
    };
    timers."trash-empty" = {
      Unit = {
        Description = "Manage Trash daily";
      };
      Timer = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
      Install = {
        WantedBy = [ "timers.target" ];
      };
    };
  };
}
