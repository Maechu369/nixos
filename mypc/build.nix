{ ... }:
{
  nix.settings = {
    build-dir = "/build";
  };

  # nix (2.24+) の build-dir (ビルド/一時ファイルの書き先) を tmpfs にする。
  # /build を生やすとビルドの一時ファイル (nix-<pid>-<random> の作業ディレクトリ) は
  # RAM に乗り、disk (root の ext4) に触らなくなる。size を決めた tmpfs なので、
  # 上限を超えると書けなくなる = 大きなビルド (large C++ 等) に size が足りないなら上げる。
  # /build が無いと sandbox が落ちるので fileSystems で生やせるのは初回以降のみ。
  # mode=0755: tmpfs を root:root 所有の rwxr-xr-x でマウントする
  # (tmpfs 既定の 1777 = world writable + sticky bit ではなく 755 に固定)。
  fileSystems."/build" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [
      "size=32G"
      "noatime"
      "nodev"
      "nosuid"
      "mode=0755"
    ];
  };
}
