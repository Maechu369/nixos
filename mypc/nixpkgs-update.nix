# 毎日 JST03:00 に flake lock を更新し、system を build して commit するサービス。
#
# 作業は /etc/nixos (= /home/hiroki/nixos) の worktree (StateDirectory の下) で
# 行う。もとの作業ツリーには触らないので、ユーザが master で自由に作業できる。
#
# 電源オフ / スリープで発火出来なかった日は Persistent = true により起動後に
# 巻き戻して走らせるので、翌日以降に持ち越しされる。
#
# 手順 (systemd.nixpkgs-update.service):
#   1. 作業ツリーに worktree を生やす (無い場合は master から branch pkgs を作る)
#   2. 作業前 (この location = 作業ツリー HEAD) を控える
#   3. master を pkgs に merge する
#   4. nix flake update で lock file を最新の入力に更新する
#   5. 3 と 4 の両方に更新が無い (master の merge 済みで lock file が動かない)
#      場合は 6 以降をスキップする
#   6. nixos-rebuild build (system.build.toplevel の build) が成功することを
#      確認する。switch しないので root = sudo は不要。失敗したら 3 以降の
#      変更 (merge commit と lock file) を roll back して失敗で抜ける
#   7. lock file が動いた時だけ commit する
#
# service はユーザ権限 (User = username) で動かす。store に書くのは nix daemon
# (root) なので、この service 自身は権限を必要としない。
{
  pkgs,
  username,
  ...
}:
let
  # 作業ツリーの元 (/etc/nixos = このリポジトリの symlink)。flake.nix / flake.lock
  # がこのリポジトリにある
  main = "/etc/nixos";
  # 作業をする worktree。service を起動するユーザが書けるように StateDirectory
  # (StateDirectory = "nixpkgs-update" → /var/lib/nixpkgs-update) の下に置く
  worktree = "/var/lib/nixpkgs-update/worktree";
  # nixos-rebuild に渡す flake の nixosConfigurations の key
  system = "mypc";
  # 作業 branch。worktree を生やす時に master から作る
  branch = "pkgs";
in
{
  systemd.services."nixpkgs-update" = {
    description = "Update flake lock, build the system and commit";
    # flake update / build で net が必要
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      # ユーザ権限で動かす (worktree と repo の owner として git が触れる)
      User = username;
      Group = "users";
      # worktree を置く場所。起動時に作られ このユーザが書けるになる
      StateDirectory = "nixpkgs-update";
      # flake update から build まで全体
      TimeoutMaxSec = 12 * 3600;
      CPUQuota = "50%";
    };
    # git commit (pre-commit hook) と nixos-rebuild が自分の tool を探せるようにする
    environment = {
      GIT_AUTHOR_NAME = "nixpkgs-update";
      GIT_AUTHOR_EMAIL = "nixpkgs-update@home.arpa";
      GIT_COMMITTER_NAME = "nixpkgs-update";
      GIT_COMMITTER_EMAIL = "nixpkgs-update@home.arpa";
    };
    path = with pkgs; [
      gnugrep
      git
      nix
      nixos-rebuild
    ];
    script = ''
      set -euo pipefail

      # 1. 作業ツリーに worktree を生やす。無い場合は master (main の HEAD) から
      # branch ${branch} を作って読む。master 自体には触れない
      if git -C ${main} worktree list --porcelain | grep -q "^worktree ${worktree}$"; then
        echo "worktree: ${worktree} は存在します"
      else
        echo "worktree: ${worktree} を ${main} の branch ${branch} から作ります"
        git -C ${main} worktree add ${worktree} ${branch}
      fi
      cd ${worktree}

      # 2. 以降で作る commit (merge) と lock file の変更を、build 失敗時に
      # この位置まで roll back する
      old_head=$(git rev-parse HEAD)
      echo "worktree: HEAD = $old_head"

      # 3. master を pkgs に merge する。master が既に merge 済みなら
      # "Already up to date" と出て何も変わらないので、更新フラグを下に伝える
      merge=$(git merge --no-edit --no-ff master 2>&1) || true
      echo "$merge"
      merged=0
      if echo "$merge" | grep -qi "Already up to date"; then
        merged=1
      fi

      # 4. lock file を最新の入力に更新する
      nix flake update --flake ${worktree}

      # 5. 3 と 4 の両方に更新が無ければ 6 以降をスキップする
      lock_changed=0
      if ! git diff --quiet HEAD -- flake.lock; then
        lock_changed=1
      fi
      if [ "$merged" = 1 ] && [ "$lock_changed" = 0 ]; then
        echo "master の merge も lock file の更新も無いので build / commit をスキップします"
        exit 0
      fi

      # 6. nixos-rebuild が成功することを確認する。switch しないので root 不要。
      # 失敗したら 3 以降 (merge commit と lock file) の変更を roll back する
      if ! nixos-rebuild --flake "${worktree}#${system}" -L build; then
        echo "build に失敗しました。$old_head まで roll back します"
        git reset --hard "$old_head"
        exit 1
      fi

      # 7. lock file が動いた時だけ commit する
      git add flake.nix flake.lock
      if git diff --quiet --staged; then
        echo "lock file に更新がなかったので commit しません"
        exit 0
      fi
      git commit -m "nix: flake lock を更新し build しました"
    '';
  };

  systemd.timers."nixpkgs-update" = {
    wantedBy = [ "timers.target" ];
    partOf = [ "timers.target" ];
    timerConfig = {
      # OnCalendar の時刻はシステムの locale (/etc/localtime = Asia/Tokyo) で
      # 評価されるので、そのまま JST03:00 と書く
      OnCalendar = "*-*-* 03:00:00";
      # 電源オフ / スリープで発火出来なかった日を起動後の巻き戻しで走らせる
      # = 実行出来なかった日を翌日以降に持ち越す
      Persistent = true;
      # 巻き戻し (Persistent) はこの幅以内に着地する。既定 (60s) だと
      # 03:00 ぴったりの発火が保証できない幅なので縮める
      AccuracySec = "1min";
      Unit = "nixpkgs-update.service";
    };
  };
}
