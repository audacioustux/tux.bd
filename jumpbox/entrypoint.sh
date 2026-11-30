#!/bin/sh
# On first start, make this jumpbox's key. It lives in the home volume, never
# in the image or the repo, and survives rebuilds.
set -eu
key="$HOME/.ssh/id_ed25519"
if [ ! -f "$key" ]; then
  mkdir -p -m 700 "$HOME/.ssh"
  ssh-keygen -q -t ed25519 -N "" -C "jumpbox@mac $(date +%F)" -f "$key"
  echo "New key; allow it on each machine (see README.md):"
  cat "$key.pub"
fi
exec "$@"
