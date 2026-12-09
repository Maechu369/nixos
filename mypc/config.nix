# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{ pkgs, nixos-hardware, ... }: {
  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
    ./extra-hardware-configuration.nix
    nixos-hardware.nixosModules.common-cpu-amd
    nixos-hardware.nixosModules.common-pc-ssd
    ./tpm.nix
    ./gpu.nix
    ./wol.nix
    ./dns.nix
    ./build.nix
    ./backup.nix
    ./audit.nix

    ../component
    ../component/trusted-users.nix
    ../component/desktop
    ./openssh.nix
    ../component/clamav.nix
    ./acme.nix
    ./tailscale.nix
    ./samba.nix
    ./containers
    ./plasma.nix
    ./docker.nix
    ./llama.nix
    ./basalt.nix
    ./comfyui.nix
    ./pi/notify.nix
  ];
  networking.hostName = "mypc";
  environment.systemPackages = [
    pkgs.zenn-cli
  ];

  # Enable touchpad support (enabled default in most desktopManager).
  # services.xserver.libinput.enable = true;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "25.05"; # Did you read the comment?
}
