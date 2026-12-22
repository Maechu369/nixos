{
  description = "NixOS config";
  nixConfig = {
    extra-substituters = [
      "https://cache.nixos-cuda.org"
      "https://microvm.cachix.org"
    ];
    extra-trusted-public-keys = [
      "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
      "microvm.cachix.org-1:oXnBc6hRE3eX5rSYdRyMYXnfzcCxC7yKPTbZXALsqys="
    ];
  };
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixos-hardware = {
      url = "github:NixOS/nixos-hardware/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    flake-parts.url = "github:hercules-ci/flake-parts";
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    xremap = {
      url = "github:xremap/nix-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixvim = {
      url = "github:nix-community/nixvim";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    git-hooks-nix = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Keep Hermes' own locked nixpkgs and build inputs. Following the host's
    # newer nixpkgs makes its patchelf patch fail to apply.
    hermes-agent.url = "github:NousResearch/hermes-agent/v0.23.6";
    oh-my-pi = {
      url = "github:can1357/oh-my-pi";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pi = {
      url = "github:earendil-works/pi";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      nixpkgs,
      nixos-hardware,
      home-manager,
      flake-parts,
      sops-nix,
      plasma-manager,
      xremap,
      nixvim,
      microvm,
      oh-my-pi,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "x86_64-linux" ];
      _module.args = {
        username = "hiroki";
        ip = import component/ip.nix;
      };
      imports = [
        ./mypc
        ./letsnote
        ./iso
        ./minimum
        ./openclaw
        inputs.git-hooks-nix.flakeModule
      ];
      perSystem =
        {
          config,
          self',
          inputs',
          pkgs,
          ...
        }:
        {
          pre-commit = {
            settings.hooks = {
              nixfmt.enable = true;
              git-secrets = {
                enable = true;
                name = "git-secrets";
                description = "Prevent committing secrets with git-secrets";
                entry = "${pkgs.git-secrets}/bin/git-secrets --scan";
                pass_filenames = false;
                package = pkgs.git-secrets;
              };
            };
          };
          devShells.default = pkgs.mkShellNoCC {
            shellHook = ''
              ${config.pre-commit.shellHook}
              ${pkgs.git-secrets}/bin/git-secrets --register-aws
              # 作業ツリーの相対パスで登録する。storeパスだと編集した secrets-patterns.txt が次回 dev shell まで反映されない
              ${pkgs.git-secrets}/bin/git-secrets --add-provider -- cat secrets-patterns.txt
              echo "regenerate .pre-commit-config.yaml"
            '';
            packages = config.pre-commit.settings.enabledPackages;
          };

          packages =
            (import ./component/home/nixvim/export.nix {
              inherit pkgs;
              username = "hiroki";
              lib = pkgs.lib;
              inherit (inputs) home-manager nixvim;
            })
            // (import ./component/home/zsh/export.nix {
              inherit pkgs;
              username = "hiroki";
              inherit (inputs) home-manager;
            });
        };
    };
}
