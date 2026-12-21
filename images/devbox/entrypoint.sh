#!@shell@
# shellcheck shell=bash
# sshd runs as the developer, so it can log in this user and nobody else.
set -eu
export PATH=@env@/bin HOME=/home/vscode
key=$HOME/.devbox/ssh_host_ed25519_key
if [ ! -f "$key" ]; then
  (umask 077; mkdir -p "$HOME/.devbox")
  ssh-keygen -q -t ed25519 -N "" -f "$key"
fi
exec @openssh@/bin/sshd -D -e -f @sshd@
