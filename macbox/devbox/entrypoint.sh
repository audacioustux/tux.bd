#!/bin/sh
# Make the host key once (it lives in the home volume), then run sshd as the
# developer: unprivileged, so it can log in this user and nobody else.
set -eu
key="$HOME/.macbox/ssh_host_ed25519_key"
if [ ! -f "$key" ]; then
  mkdir -p -m 700 "$HOME/.macbox"
  ssh-keygen -q -t ed25519 -N "" -f "$key"
fi
exec /usr/sbin/sshd -D -e -f /etc/macbox/sshd_config
