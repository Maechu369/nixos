# 毎日 JST03:00 に flake lock を更新し、system を build して commit するサービス。
#
# 作業は /etc/nixos (= /home/hiroki/nixos) の worktree (StateDirectory の下) で
# 行う。もとの作業ツリーには触らないので、ユーザが master で自由に作業できる。
#
# 電源オフ / スリープで 03:00 の発火を通過した場合は巻き戻しはせず (Persistent
# なし)、そのまま次の 03:00 を待つ (＝実行出来なかった日はスキップ)。
#
# 手順 (systemd.nixpkgs-update.service):
#   1. 作業ツリーに worktree を生やす (無い場合は master から branch update を作る)
#   2. 作業前 (この location = 作業ツリー HEAD) を控えて EXIT trap を仕掛ける。
#      以降で非 0 で抜ける (merge 衝突, flake update 失敗, build 失敗 など)
#      時はこの位置まで roll back する
#   3. master を pkgs に merge する
#   4. nix flake update で lock file を最新の入力に更新する
#   5. 3 と 4 の両方に更新が無い (master の merge 済みで lock file が動かない)
#      場合は 6 以降をスキップする
#   6. nixos-rebuild build (system.build.toplevel の build) を実行する。switch
#      しないので root = sudo は不要
#   7. lock file が動いた時だけ commit する (GPG 署名は off)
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
  branch = "update";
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
      # (oneshot なので start が起動からの合計時間。既定の TimeoutStartSec (90s)
      # だと足りない)
      TimeoutStartSec = 12 * 3600;
      CPUQuota = "50%";
    };
    # git commit (pre-commit hook) と nixos-rebuild が自分の tool を探せるようにする
    environment = {
      GIT_AUTHOR_NAME = "nixpkgs-update";
      GIT_AUTHOR_EMAIL = "nixpkgs-update@home.arpa";
      GIT_COMMITTER_NAME = "nixpkgs-update";
      GIT_COMMITTER_EMAIL = "nixpkgs-update@home.arpa";
      # service 側には gpg agent が無いので commit.gpgsign=true が効いていると
      # commit が失敗する。この service での commit は署名しない
      GIT_CONFIG_COUNT = "1";
      GIT_CONFIG_KEY_0 = "commit.gpgsign";
      GIT_CONFIG_VALUE_0 = "false";
    };
    path = with pkgs; [
      gnugrep
      gawk
      git
      git-secrets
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
        git -C ${main} worktree add --force ${worktree} ${branch}
      fi
      cd ${worktree}

      # 2. 以降で作る commit (merge) と lock file の変更を、非 0 で抜ける時に
      # この位置まで roll back する
      old_head=$(git rev-parse HEAD)
      echo "worktree: HEAD = $old_head"
      trap 'if [ "$?" -ne 0 ]; then
        echo "失敗したので $old_head まで roll back します"
        git reset --hard "$old_head"
      fi' EXIT

      # 3. master を ${branch} に merge する。master が HEAD に既に merge 済み
      # (master 側に新しい commit が無い) なら更新無しと見る
      git merge --no-edit --no-ff master || true
      merged=0
      if git merge-base --is-ancestor master HEAD; then
        merged=1
      fi

      # 4. lock file を最新の入力に更新する
      nix flake update --flake ${worktree}

      # .pre-commit-config.yaml は .gitignore されているため、worktree には
      # 通常は存在しない。flake の devShell の shellHook が生成と hook の
      # インストールも行うので、commit 前に実行する
      if [ ! -f .pre-commit-config.yaml ]; then
        echo ".pre-commit-config.yaml を flake から生成します"
        nix develop . --command true
      fi

      # 5. 3 と 4 の両方に更新が無ければ 6 以降をスキップする
      lock_changed=0
      if ! git diff --quiet HEAD -- flake.lock; then
        lock_changed=1
      fi
      if [ "$merged" = 1 ] && [ "$lock_changed" = 0 ]; then
        echo "master の merge も lock file の更新も無いので build / commit をスキップします"
        exit 0
      fi

      # 6. nixos-rebuild を実行する。switch しないので root 不要。失敗したら
      # set -e で抜けて、上の EXIT trap が roll back する
      nixos-rebuild --flake "${worktree}#${system}" -L build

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
      # 発火の揺らぎ幅。03:00 ぴったりに固定せず、この幅 (既定 1min) 以内に
      # ランダムに着地させる。1h に拡大して深夜〜早朝に散らす
      AccuracySec = "1h";
      Unit = "nixpkgs-update.service";
    };
  };
}
