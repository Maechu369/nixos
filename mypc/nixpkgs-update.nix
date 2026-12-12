# 毎日 JST03:00 に nixpkgs input を Hydra の最新成功 build に合わせて更新し、
# system を build して commit するサービス。
#
# 作業は /home/hiroki/nixos の worktree (StateDirectory の下) で行う。
# もとの作業ツリーには触らないので、ユーザが master で自由に作業できる。
#
# 電源オフ / スリープで発火出来なかった日は Persistent = true により起動後に
# 巻き戻して走らせるので、翌日以降に持ち越しされる。
#
# 手順 (systemd.nixpkgs-update.service):
#   1. hydra-check で最新の成功 build を引き、その build ページから
#      nixpkgs の git rev を得る
#   2. 作業ツリーに worktree を生やす (無い場合は master から branch pkgs を作る)
#   3. master を pkgs に merge する
#   4. flake.nix の nixpkgs.url の hash を上の rev に書き換える。
#      既に同じなら以降 (flake update / rebuild / commit) をスキップする
#   5. nix flake update
#   6. nixos-rebuild build (system.build.toplevel の build) が成功することを
#      確認する。switch しないので root = sudo は不要
#   7. commit する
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
  # hydra-check の job 名。flake の nixpkgs input は github:nixos/nixpkgs/<rev>
  # = nixos-unstable 系なので nixos/unstable の最新の成功 build を最新とする
  job = "nix";
in
{
  systemd.services."nixpkgs-update" = {
    description = "Update nixpkgs input to the latest Hydra build and build the system";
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
      coreutils
      curl
      git
      gnugrep
      gnused
      jq
      nix
      nixos-rebuild
    ];
    script = ''
      set -euo pipefail

      # 1. hydra-check で最新の成功 build を引き、build ページから nixpkgs の rev を得る
      rev=$(
        ${pkgs.hydra-check}/bin/hydra-check ${job} --short --json |
          ${pkgs.jq}/bin/jq -r 'to_entries[].value[] | select(.success) | .build_url' |
          tail -n 1 |
          ${pkgs.findutils}/bin/xargs --no-run-if-empty ${pkgs.curl}/bin/curl --silent --location |
          sed -n 's,.*full revision: \([0-9a-f]*\).*,\1,p' |
          tail -n 1
      )
      echo "hydra: 最新の成功 build の nixpkgs rev = $rev"
      test -n "$rev"

      # 2. 作業ツリーに worktree を生やす。無い場合は master (main の HEAD) から
      # branch ${branch} を作って読む。master 自体には触れない
      if git -C ${main} worktree list --porcelain | grep -q "^worktree ${worktree}$"; then
        echo "worktree: ${worktree} は存在します"
      else
        echo "worktree: ${worktree} を ${main} の branch ${branch} から作ります"
        git -C ${main} worktree add ${worktree} ${branch}
      fi
      cd ${worktree}

      # 3. master を pkgs に merge する
      git merge --no-edit --no-ff master

      # 4. nixpkgs.url の hash を上の rev に変更する。同じなら以降をスキップ
      current=$(sed -n 's,.*nixpkgs.url = "github:nixos/nixpkgs/\([0-9a-f]*\)".*,\1,p' flake.nix)
      echo "flake.nix: nixpkgs rev = $current"
      if [ "$current" = "$rev" ]; then
        echo "nixpkgs.url は最新 ($rev)。flake update / build / commit をスキップします"
        exit 0
      fi
      sed -i -E 's#(nixpkgs\.url = "github:nixos/nixpkgs/)[0-9a-f]+(")#\1'"$rev"'\2#' flake.nix

      # 5. nix flake update
      nix flake update --flake ${worktree}

      # 6. nixos-rebuild が成功することを確認する。switch しないので root 不要
      nixos-rebuild --flake "${worktree}#${system}" -L build

      # 7. commit
      git add flake.nix flake.lock
      git commit -m "nix: nixpkgs ($rev) を更新し build しました"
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
