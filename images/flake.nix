{
  description = "Container images, built with Nix and pinned by flake.lock";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { nixpkgs, ... }: {
    packages = nixpkgs.lib.genAttrs [ "aarch64-linux" "x86_64-linux" ] (system:
      let pkgs = nixpkgs.legacyPackages.${system};
      in {
        devbox = pkgs.callPackage ./devbox { };
        proxy = pkgs.callPackage ./proxy { };
        jumpbox = pkgs.callPackage ./jumpbox { };
      });
  };
}
