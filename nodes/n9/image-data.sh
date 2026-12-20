#!/bin/sh
# Stock NixOS user data, never the user data of a running agent host.
set -eu
systemd-run --unit=n9-image --setenv=PATH=/run/current-system/sw/bin \
  --setenv=NIX_CONFIG='experimental-features = nix-command flakes' \
  --property=RuntimeMaxSec=60min --property=FailureAction=poweroff \
  sh -eu -c '
    if ! nixos-rebuild boot --flake "github:audacioustux/tux.bd/@revision@?dir=nodes/n9#n9" >/run/n9-image.log 2>&1; then
      tail -n 15 /run/n9-image.log | sed "s/^/n9-image: /" >/dev/console
      exit 1
    fi
    rm -f /etc/ssh/ssh_host_* /root/.ssh/authorized_keys /etc/ec2-metadata/*
    : >/etc/machine-id
    sync
    echo "n9-image: built @revision@" >/dev/console
    systemctl poweroff'
