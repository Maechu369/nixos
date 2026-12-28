{ ip, ... }:
let
  hostAddress = "192.168.64.1";
  localAddress = "192.168.64.3";
  domain = "gitea.home.arpa";
in
{
  containers."gitea" = {
    autoStart = true;
    privateNetwork = true;
    privateUsers = "pick";
    inherit hostAddress;
    inherit localAddress;
    config = ./gitea.nix;
  };
  services.nginx.virtualHosts."${domain}" = {
    forceSSL = true;
    useACMEHost = domain;
    locations."/" = {
      proxyPass = "http://${localAddress}:3000";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        allow ${ip.tailscale-mypc}/32;
        allow ${ip.mypc}/32;
        allow ${ip.letsnote}/32;
        # Hermes microVM can use the Gitea API and Git HTTP(S) endpoint.
        allow 192.168.65.2/32;
        deny all;
      '';
    };
    listen = [
      {
        addr = "0.0.0.0";
        port = 443;
        ssl = true;
      }
      {
        addr = "0.0.0.0";
        port = 80;
      }
    ];
  };
  security.acme.certs."${domain}" = {
    server = "https://step-ca.home.arpa:9000/acme/acme/directory";
    webroot = "/var/lib/acme/acme-challenge";
    group = "nginx";
  };
}
