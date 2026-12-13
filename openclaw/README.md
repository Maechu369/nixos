# openclaw

MicroVM (microvm.nix) 上で動作するOpenclawホスト. mypc 上では `mypc/default.nix` の `microvm.vms.openclaw.flake = self` で起動し、`mypc/containers/openclaw.nix` が `openclaw.home.arpa` をリバースプロキシする.

- `default.nix` — flake出力 (`microvm.nixosModules.microvm` + home-manager)
- `config.nix` — MicroVM構成のNixOS設定
- `home.nix` — rootユーザーのHome Manager設定
- `openclaw.nix` — `pkgs.openclaw` のビルド調整 (overrideAttrs)

## 共有コンポーネント

- `../component/locale.nix` — タイムゾーン / ロケール / フォント設定の共通モジュール。
  `config.nis` の `imports` で読み込んでおり、VM 内では Noto CJK と絵文字
  (`fontDir`) が利用可能な状態で起動する (デスクトップ表示用)。

## デスクトップ (:1) による閲覧・操作

microVM には PCI グラフィクスデバイスも KMS も無いため、TigerVNC の **Xvnc**
(RFB サーバー内蔵の X server) をディスプレイとして起動する構成にした。
全面的にソフトウェアレンダリング (`LIBGL_ALWAYS_SOFTWARE=1`) で動作する。

- `x-vnc.service` — `Xvnc :1 -geometry 1920x1080 -depth 24 -ac` (:5901)
    - 初回起動時に VNC パスワード (`openclaw`) を `/root/.vnc/passwd` に生成する。
    - `-ac` により X クライアントのアクセス制御を無効化しているため、
      `openclaw` ユーザー (gateway) は cookie なしで :1 に接続できる。
- `x-session.service` — Openbox セッション (日本語配列読込, DPMS/スクリーンセーバ無効化)。
- `novnc-web.service` — websockify による noVNC 中継 (:6080 → localhost:5901)。

openclaw gateway 自体は `DISPLAY=:1` と `xdotool` / `scrot` / `xclip` を PATH に
持つので、同一 VM 内でスクリーンショット取得と合成入力 (XTEST) ができる。

閲覧経路 (firewall で許可, tap ネットワークセグメントからのみ到達可):

- `vncviewer 192.168.65.2:5901` (パスワード `openclaw`)
- `http://192.168.65.2:6080/vnc.html?host=...&password=openclaw` (noVNC)

デスクトップスタックはソフトウェアレンダリングのため CPU・メモリを多く消費する。
`microvm.mem = 8192; microvm.smp = 4;` に増量している (ホストの余裕に合わせて調整)。
