# MicroVM インフラ設定 (hypervisor リソース, 情報端末, ネットワークとファイアウォール, 管理 SSH key)
{ pkgs, lib, ... }:

let
  mac = "02:00:00:00:00:01";
in
{
  # microvm-run の qemu 起動用 (microvm.writableStoreOverlay が使うカーネルモジュール)。
  boot.kernelModules = [ "overlay" ];

  networking.firewall.enable = true;

  # 管理・運用端口 (rule 1: VM)。アプリ/デスクトップの端口は各ドメインファイルで定義する。
  networking.firewall.allowedTCPPorts = [
    22 # root SSH (公開鍵のみ, 上記 root key 参照)
  ];

  users.users."root" = {
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFbkbVhapmW864se06Wk+IWzm5XmfsP0nohg0MVX9b1i openpgp:0x67DC50BF"
    ];
  };

  microvm = {
    hypervisor = "qemu";

    interfaces = [
      {
        type = "tap";
        id = "vm-openclaw";
        inherit mac;
      }
    ];

    # デスクトップスタック (Xvnc ソフトウェアレンダリング + ブラウザ) は RAM・CPU を多く消費するため増量した。
    vcpu = 4;
    mem = 8192;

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
  };
}
