#!/bin/sh
# The machine that makes an image of the unit's system (spot.sh image), as its
# user data: the stock NixOS image builds the system for its next start, forgets
# what is this machine's own, says how it went, and powers off. Its disk becomes
# the image. @revision@ is filled in by spot.sh. What it says on its console,
# AWS shows some minutes after it stops.
# shellcheck disable=SC2016 # expanded by the inner shell
systemd-run --unit=unit-image --setenv=PATH=/run/current-system/sw/bin \
  --setenv=NIX_CONFIG='experimental-features = nix-command flakes' \
  --property=RuntimeMaxSec=60min --property=FailureAction=poweroff \
  sh -c '
    say() { echo "$1" > /dev/console; }
    if nixos-rebuild boot --flake "github:audacioustux/tux.bd/@revision@?dir=roles/spot#unit-group" > /run/unit-image.log 2>&1; then
      rm -f /etc/ssh/ssh_host_* /root/.ssh/authorized_keys
      : > /etc/machine-id
      journalctl --rotate && journalctl --vacuum-time=1s
      say "unit-image: built @revision@"
    else
      tail -n 20 /run/unit-image.log | while IFS= read -r line; do say "unit-image| $line"; done
      say "unit-image: failed"
    fi
    sync
    sleep 5
    systemctl poweroff'
