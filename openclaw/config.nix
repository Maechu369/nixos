# ルートモジュール (openclaw MicroVM) — 設定はドメイン別ファイルへ分割した:
#   1. vm.x           … MicroVM インフラ (hypervisor/ネットワーク/firewall 基底/SSH key)
#   2. gui.x           … デスクトップ (:1, VNC/noVNC, openGL ソフトウェアレンダリング)
#   3. application.x    … OpenClaw アプリ自体 (gateway/パッケージ/ポート/ユーザー)
# 共通: ../component/locale.nix — タイムゾーン, ロケール, フォント設定。
{ ... }:

{
  imports = [
    ../component/locale.nix
    ./vm.nix
    ./gui.nix
    ./application.nix
  ];

  networking.hostName = "openclaw";
  system.stateVersion = "26.11";
}
