#!/usr/bin/env bash
# pack-system.sh SYSTEM FOLDER: what deploy.sh needs of a finished system.
#   public       the store paths the public cache has, signed by it
#   own          the others, which only this build has
#   own.nar.zst  those, for nix-store --import
set -euo pipefail
system=$1
mkdir -p "$2"
cd "$2"
: >own
: >public
nix --extra-experimental-features nix-command path-info --recursive --sigs "$system" | sort |
  awk '{ to = "own"; for (i = 2; i <= NF; i++) if ($i ~ /^cache\.nixos\.org-1:/) to = "public"; print $1 >to }'
mapfile -t own <own
nix-store --export "${own[@]}" | zstd -q -T0 -o own.nar.zst
