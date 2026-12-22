# hermes

MicroVM (microvm.nix) 上で動作する Hermes Agent ホスト. mypc 上では `mypc/default.nis` の `microvm.vms.hermes.flake = self` で起動し、`mypc/containers/hermes.nix` が `hermes.home.arpa` をリバースプロキシする.

設定はドメイン別モジュールへ分割し, ルートモジュール (config.nix) の `imports` で読み込む. 共有コンポーネント (タイムゾーン/ロケール/フォント) は上位リポジトリの `../component/locale.nis` にある.

| ファイル | ドメイン | 内容 |
|---|---|---|
| `config.nix` (root) | 共通基盤 | hostname, system.stateVersion, firewall enable, 各モジュールの imports |
| `default.nix` | flake 出力 | nixosSystem モジュール列 (config.nix + home-manager), microvm.nix 評価設定 |
| `home.nix` | root HM | root ユーザーの Home Manager 設定 |

## VM (microvm.nis)

- `microvm.vcpu = 4; microvm.mem = 4096` (ホストの RAM 圧力を抑えるため 4 GiB に設定)
- tap インターフェース (`vm-hermes`, MAC `mac.nix`), 静的アドレス `192.168.65.2/24`
- 永続ボリューム `/var/lib` と `/home/openclaw`, store overlay 用 kernel module (overlay)
- VM rename後も、既存の `openclaw` ユーザー・`/home/openclaw`・`/var/lib/volumes/openclaw` のイメージは、データとrollback保護のため維持します

## GUI デスクトップ (:1) による閲覧・操作

microVM に PCI グラフィクスデバイスも KMS も無いため, TigerVNC の **Xvnc** (RFB サーバー内蔵 X server, 全面ソフトウェアレンダリング) をディスプレイとして使用. agent は `DISPLAY=:1` に直接接続してスクショ (`scrot`) と合成入力 (`xdotool`) を行う.

- `gui.nix` — x-vnc.service (:5901), x-session (Openbox, JP 配列読込, DPMS/スクリーンセーバ無効化), novnc-web (:6080), hardware.opengl による software GL
- 初期 VNC パスワードは `"openclaw"` (初回のみ `/root/.vnc/passwd` に自動生成)

## レガシー OpenClaw アプリケーション (rollback用)

- insecure package (`openclaw-2026.10.5`) を隔離された microVM 内でのみ許容する
- gateway サービス (`systemd.services.openclaw`) — `DISPLAY=:1` + PATH にデスクトップ操作用ツール (xdotool/scrot/xclip) 付き; OpenClaw API :18789, root SSH 公開鍵のみログイン可

閲覧経路は firewall で許可された VM 内セグメントからのみ到達可能:

- `vncviewer 192.168.65.2:5901` (パスワード `openclaw`)
- `http://192.168.65.2:6080/vnc.html?host=...&password=openclaw` (noVNC)

## 共有コンポーネント

- `../component/locale.nis` — タイムゾーン / ロケール / フォント設定の共通モジュール. VM 内では Noto CJK と絵文字 (`fontDir`) が利用可能な状態で起動する (デスクトップ表示用).
