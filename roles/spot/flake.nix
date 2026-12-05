{
  description = "A spot unit: an EC2 machine that is only a worker for `remote` (README.md)";

  # The same pin as ../../images (its flake.lock, copied): the weekly update moves both.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { self, nixpkgs }: {
    nixosConfigurations.unit = nixpkgs.lib.nixosSystem {
      # the whole repository, for the devbox it builds from ../../images
      specialArgs.repo = self.sourceInfo.outPath;
      modules = [ ./unit.nix { nixpkgs.hostPlatform = "aarch64-linux"; } ];
    };
  };
}
