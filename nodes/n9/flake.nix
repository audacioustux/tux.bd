{
  description = "n9: a replaceable ARM64 development host in Stockholm";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  # Zellij 0.46 pings web clients, so an idle connection survives proxies.
  # Drop this input once the release above carries it.
  inputs.nixpkgs-zellij.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { nixpkgs, nixpkgs-zellij, ... }: {
    nixosConfigurations.n9 = nixpkgs.lib.nixosSystem {
      modules = [
        ./host/configuration.nix
        {
          nixpkgs.hostPlatform = "aarch64-linux";
          nixpkgs.overlays = [
            (_: _: { inherit (nixpkgs-zellij.legacyPackages.aarch64-linux) zellij; })
          ];
        }
      ];
    };
  };
}
