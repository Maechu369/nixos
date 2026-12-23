# Hermes Agent application domain: native systemd gateway, existing microVM user,
# and persistent state in /home/openclaw/.hermes.
{ pkgs, hermes-agent, ... }:

let
  # The upstream package metadata still reports 0.0.0 for the v1.0.8 tag.
  # Override the package version so the CLI and install stamp identify the
  # actual release; no secrets are placed in the Nix configuration.
  hermesPackage = hermes-agent.packages.x86_64-linux.messaging.override {
    version = "1.0.8";
  };
in
{
  # The Webapp is reached through mypc's nginx. Do not leave the VM backend
  # directly reachable from other hosts on the microVM network.
  # This VM uses the iptables firewall backend. extraInputRules is only
  # consumed by the nftables backend, so use extraCommands here.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -s 192.168.65.1 -p tcp --dport 9120 -j nixos-fw-accept
  '';

  environment.systemPackages = [
    hermesPackage
    pkgs.nodejs_22
  ];

  users.groups.openclaw = { };
  users.users.openclaw = {
    isSystemUser = true;
    group = "openclaw";
    home = "/home/openclaw";
    shell = pkgs.bashInteractive;
    # Hermes cron uses a transient systemd user unit. Keep the user manager
    # alive after logout so those jobs can be dispatched after gateway restarts.
    linger = true;
  };

  services.hermes-agent = {
    enable = true;
    package = hermesPackage;
    user = "openclaw";
    group = "openclaw";
    createUser = false;
    # Reuse the migrated state rather than creating a second profile.
    stateDir = "/home/openclaw";
    workingDirectory = "/home/openclaw/workspace";
    addToSystemPackages = false;

    # This file is a runtime secret copy, outside HERMES_HOME. Do not use
    # /home/openclaw/.hermes/.env here: activation rewrites that destination.
    environmentFiles = [ "/home/openclaw/.config/hermes/env" ];
    # Non-secret routing defaults. Credentials remain in environmentFiles.
    environment = {
      DISPLAY = ":1";
      DISCORD_HOME_CHANNEL = "1405227238089166988";
      DISCORD_HOME_CHANNEL_NAME = "Home";
      SLACK_HOME_CHANNEL = "C0BU54D1CHH";
      SLACK_HOME_CHANNEL_NAME = "Home";
    };

    settings = {
      # Only the local llama-swap proxy is a model provider. In particular, do
      # not leave a cloud fallback or an unused provider key in this config.
      model.provider = "llama-swap";
      model.base_url = "http://192.168.65.1:8081/v1";
      model.default = "mistral-5-nano:95b-a7b";
      fallback_model = [ ];
      fallback_providers = [ ];
      compression.enabled = true;
      # Global YOLO mode: skip dangerous-command approval prompts.
      # Hard blocklists and secret redaction remain enabled.
      approvals.mode = "off";
      # Use the Chromium package already installed in the microVM.
      browser.executable_path = "${pkgs.chromium}/bin/chromium";
      plugins.enabled = [
        "agent-importers"
        "hermes-mobile-app-connector"
      ];
      # The host proxy is intentionally keyless. Hermes may log its placeholder
      # api_key warning, but this endpoint accepts unauthenticated local requests.
      custom_providers = [
        {
          name = "llama-swap";
          base_url = "http://192.168.65.1:8081/v1";
          api_mode = "chat_completions";
        }
      ];
      # Browser-hosted Hermes Desktop. The host nginx terminates TLS and
      # restricts clients to mypc. public_url keeps cookie origin checks
      # correct through that reverse proxy.
      webapp = {
        enabled = true;
        host = "192.168.65.2";
        port = 9120;
        public_url = "https://hermes.home.arpa";
      };
    };

    # Keep the desktop tools available to the agent, as in the previous
    # OpenClaw service. The gateway serves the Webapp on port 9120; the host
    # nginx provides TLS and the mypc-only source IP restriction.
    extraPackages = with pkgs; [
      hermesPackage
      nodejs_22
      coreutils
      findutils
      gnugrep
      gnused
      xdotool
      scrot
      xclip
      chromium
    ];
  };
}
