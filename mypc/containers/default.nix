{ ... }: {
  services.nginx = {
    enable = true;
  };
  networking = {
    nat = {
      enable = true;
      internalInterfaces = [
        "ve-*"
        "vm-hermes"
      ];
      externalInterface = "enp5s0";
      enableIPv6 = false;
    };
    firewall = {
      allowedTCPPorts = [
        80
        443
      ];
      filterForward = true;
      trustedInterfaces = [
        "ve-*"
        "vm-hermes"
      ];
      extraForwardRules = ''
        iifname { "vm-hermes" } oifname { "ve-searxng" } accept
        iifname { "vm-hermes" } oifname { "ve-gitea" } tcp dport { 22, 3000 } accept
        iifname { "docker0" } accept
      '';
    };
    interfaces = {
      "vm-hermes" = {
        ipv4.addresses = [
          {
            address = "192.168.65.1";
            prefixLength = 24;
          }
        ];
      };
    };
  };
  imports = [
    ./gitea
    ./searxng
    ./files
    ./hermes.nix
  ];
}
