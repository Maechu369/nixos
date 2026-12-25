{ lib, ... }:
{
  services.gitea = {
    enable = true;
    database = {
      type = "sqlite3";
    };
    settings = {
      server = {
        HTTP_ADDR = "0.0.0.0";
        HTTP_PORT = 3000;
        ROOT_URL = "http://gitea.home.arpa";
        # Gitea への SSH アクセスを無効化し、HTTP/HTTPS のみ許可する。
        DISABLE_SSH = true;
        START_SSH_SERVER = false;
      };
    };
    lfs.enable = true;
    user = "gitea";
    group = "gitea";
  };
  networking = {
    firewall = {
      enable = true;
      allowedTCPPorts = [
        3000
      ];
    };
    useHostResolvConf = lib.mkForce false;
  };
  system.stateVersion = "26.11";
}
