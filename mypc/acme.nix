{ config, lib, ... }:
{
  services.step-ca = {
    enable = true;
    address = "0.0.0.0";
    port = 9000;
    openFirewall = false;
    intermediatePasswordFile = "/var/lib/step-ca/config/password.txt";
    settings = {
      root = "/var/lib/step-ca/certs/root_ca.crt";
      crt = "/var/lib/step-ca/certs/intermediate_ca.crt";
      key = "/var/lib/step-ca/secrets/intermediate_ca_key";
      dnsNames = [ "step-ca.home.arpa" ];
      db = {
        type = "badgerv2";
        dataSource = "/var/lib/step-ca/db";
      };
      authority = {
        policy = {
          x509 = {
            allow = {
              dns = [
                "*.home.arpa"
              ];
            };
            allowWildcardNames = false;
          };
        };
        provisioners = [
          {
            type = "ACME";
            name = "acme";
            challenges = [ "http-01" ];
          }
        ];
      };
      tls = {
        cipherSuites = [ "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256" ];
        minVersion = 1.2;
        maxVersion = 1.3;
        renegotiation = false;
      };
    };
  };

  networking.firewall.extraInputRules = ''
    ip saddr 192.168.2.0/24 tcp dport 9000 accept
    iifname "tailscale0" tcp dport 9000 accept
  '';
  security.acme = {
    acceptTerms = true;
    defaults.email = "maechu369@home.arpa";
    # 発火のばらつき(既定24h)を10分に縮める。
    # 大きいばらつきは「スリープ/電源オフ中の次に更新される時刻」を最大24h先までずらす。
    defaults.renewJitter = "10min";
  };

  # acme-renew-* タイマーを「起動から10分以内」「スリープ復帰から1時間以内」に寄せる。
  #   OnBootSec         : 起動(monotonic起点)から10分で確実発火。電源オフ後の起動を保証する。
  #   OnUnitInactiveSec : monotonic ベースなのでスリープ中は凍結し、復帰後10分以内に発火する。
  #   AccuracySec       : モジュールが 86400s/証明書数(既定 5枚で4h48m)で計算する値。
  #                       大きいと Persistent=yes の巻戻し(起動直後の即発火)がこの幅に遅れるため縮める。
  # OnBootSec/OnUnitInactiveSec はモジュールが設定していない key なので素の代入で追加できるが、
  # AccuracySec はモジュール側定義と衝突するため mkForce が要る。
  systemd.timers = lib.mapAttrs' (
    cert: _:
    lib.nameValuePair "acme-renew-${cert}" {
      timerConfig = {
        OnBootSec = "10min";
        OnUnitInactiveSec = "10min";
        AccuracySec = lib.mkForce "1min";
      };
    }
  ) config.security.acme.certs;
}
