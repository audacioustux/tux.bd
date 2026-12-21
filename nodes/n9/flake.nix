{
  description = "n9: a replaceable ARM64 development host in Stockholm";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { nixpkgs, ... }: {
    nixosConfigurations.n9 = nixpkgs.lib.nixosSystem {
      modules = [ ./host/configuration.nix { nixpkgs.hostPlatform = "aarch64-linux"; } ];
    };
  };
}
