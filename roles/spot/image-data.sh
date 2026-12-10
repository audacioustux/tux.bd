#!/bin/sh
# The machine that makes an image of the unit's system (spot.sh image), as its
# user data: the stock NixOS image builds the system for its next start, forgets
# what is this machine's own, says how it went on the console, and powers off.
# Its disk becomes the image. @revision@ is filled in by spot.sh.
systemd-run --unit=unit-image --setenv=PATH=/run/current-system/sw/bin \
  --setenv=NIX_CONFIG='experimental-features = nix-command flakes' \
  --property=RuntimeMaxSec=60min --property=FailureAction=poweroff \
  sh -c '
    if nixos-rebuild boot --flake "github:audacioustux/tux.bd/@revision@?dir=roles/spot#unit-group"; then
      rm -f /etc/ssh/ssh_host_* /root/.ssh/authorized_keys
      : > /etc/machine-id
      journalctl --rotate && journalctl --vacuum-time=1s
      echo "unit-image: built @revision@" > /dev/console
    else
      echo "unit-image: failed" > /dev/console
    fi
    sync
    systemctl poweroff'
