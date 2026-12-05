#!/bin/sh
# A spot unit's first start (README.md), filled in by OpenTofu. The stock NixOS
# image runs this; the system it builds reads no user data.
set -eu
umask 077
mkdir -p /var/lib/spot
echo '${node}' > /var/lib/spot/node
echo '${tunnel_token}' > /var/lib/spot/tunnel-token
cat > /var/lib/spot/devbox-host-key <<'KEY'
${chomp(host_key)}
KEY
# Its own unit, so that nothing of the stock image's stops it halfway; then the
# new system, with the newest kernel, from the next start on. The stock system
# does not stop itself when idle, so a failure or 90 minutes stop it here: the
# next wake runs this again.
systemd-run --unit=spot-first-start --setenv=PATH=/run/current-system/sw/bin \
  --property=RuntimeMaxSec=90min --property=FailureAction=poweroff \
  --setenv=NIX_CONFIG='experimental-features = nix-command flakes' \
  sh -c 'if nixos-rebuild boot --flake "github:audacioustux/tux.bd/${revision}?dir=roles/spot#unit"; then systemctl reboot; else systemctl poweroff; fi'
