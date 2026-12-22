# MicroVM インフラ設定 (hypervisor リソース, 情報端末, ネットワークとファイアウォール, 管理 SSH key)
{ pkgs, lib, ... }:

let
  mac = "02:00:00:00:00:01";
in
{
  # microvm-run の qemu 起動用 (microvm.writableStoreOverlay が使うカーネルモジュール)。
  boot.kernelModules = [ "overlay" ];

  # 静的アドレス (VM 内セグメント)。microvm interfaces の mac と同じ MAC で NIC を照合する。
  systemd.network = {
    enable = true;
    networks."30-lan0" = {
      matchConfig.MACAddress = mac;
      networkConfig = {
        Address = [ "192.168.65.2/24" ];
        Gateway = "192.168.65.1";
        DHCP = "no";
      };
    };
  };

  networking.firewall.enable = true;

  # 管理・運用端口 (rule 1: VM)。アプリ/デスクトップの端口は各ドメインファイルで定義する。
  networking.firewall.allowedTCPPorts = [
    22 # root SSH (公開鍵のみ, 上記 root key 参照)
  ];

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      # 上記の入れ子信頼の方針で root ログインを許可する。鍵のみ (PasswordAuthentication = false)。
      PermitRootLogin = "yes";
    };
    hostKeys = [
      {
        path = "/var/lib/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
  };

  # VM 内での nix 運用 (flakes 实验機能)。
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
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
        id = "vm-hermes";
        inherit mac;
      }
    ];

    # デスクトップスタック (Xvnc ソフトウェアレンダリング + ブラウザ) 用に 4 GiB を割り当て、ホストの RAM 圧力を抑える。
    vcpu = 4;
    mem = 4096;

    # Reuse the existing images so the VM rename does not discard data.
    writableStoreOverlay = "/var/lib/volumes/openclaw/nix-store.img";

    volumes = [
      {
        autoCreate = true;
        mountPoint = "/var/lib";
        image = "/var/lib/volumes/openclaw/var-lib.img";
        size = 24576;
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
