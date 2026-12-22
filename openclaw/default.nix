{ inputs, ... }:
let
  inherit (inputs)
    nixpkgs
    microvm
    home-manager
    hermes-agent
    ;
in
{
  flake.nixosConfigurations.openclaw = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    specialArgs = {
      inherit hermes-agent;
    };
    modules = [
      microvm.nixosModules.microvm
      hermes-agent.nixosModules.default
      ./config.nix
      home-manager.nixosModules.home-manager
      {
        home-manager = {
          useGlobalPkgs = true;
          useUserPackages = true;
          sharedModules = [
          ];
          users."root" = ./home.nix;
        };
      }
    ];
  };
}
