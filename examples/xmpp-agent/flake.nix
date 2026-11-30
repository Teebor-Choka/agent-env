{
  description = "Example: run xmpp-agent on NixOS and on nix-darwin, next to the agent-env modules";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";

    agent-env = {
      url = "github:Teebor-Choka/agent-env";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.nixpkgs-unstable.follows = "nixpkgs-unstable";
    };
    # Pinned to main until there is a tag.
    xmpp-agent-tools = {
      url = "github:kauki-labs/xmpp-agent-tools";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      agent-env,
      xmpp-agent-tools,
      nix-darwin,
      ...
    }:
    {
      nixosConfigurations.example = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          agent-env.nixosModules.sandbox
          xmpp-agent-tools.nixosModules.xmpp-agent
          ./nixos.nix
          # A bare system so the example evaluates on its own; a real host brings its own boot and file systems.
          {
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "/dev/null";
              fsType = "ext4";
            };
            system.stateVersion = "24.05";
          }
        ];
      };

      darwinConfigurations.example = nix-darwin.lib.darwinSystem {
        system = "aarch64-darwin";
        modules = [
          xmpp-agent-tools.darwinModules.xmpp-agent
          ./darwin.nix
          { system.stateVersion = 6; }
        ];
      };
    };
}
