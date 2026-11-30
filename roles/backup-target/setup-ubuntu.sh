#!/bin/bash
# Make this Ubuntu host receive tux.bd's off-machine ZFS backups
# (../nixos/backup.nix). Run as root, once, and again whenever the sender's key
# changes; it only adds what is missing.
#
#   sudo ./setup-backup-receiver.sh <parent dataset> "<sender's ssh public key>"
#   sudo ./setup-backup-receiver.sh imac/backup "ssh-ed25519 AAAA... syncoid@lap-hp1"
#
# It creates the account `zfsrecv`, whose only power is `zfs allow` on
# <parent dataset>: receive, create and destroy datasets and snapshots under it.
# The backups arrive raw: still encrypted with the sender's key, which never
# comes here, and never mounted.
set -euo pipefail
parent=${1:?parent dataset, e.g. imac/backup}
pubkey=${2:?the ssh public key of the sender}
user=zfsrecv
home=/var/lib/$user

id "$user" >/dev/null 2>&1 || useradd --system --create-home --home-dir "$home" --shell /bin/sh "$user"
install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
grep -qxF "$pubkey" "$home/.ssh/authorized_keys" 2>/dev/null || echo "$pubkey" >> "$home/.ssh/authorized_keys"
chown "$user:$user" "$home/.ssh/authorized_keys"
chmod 600 "$home/.ssh/authorized_keys"

# A backup target must stay awake: a desktop suspends after a few idle minutes
# and cuts every transfer off (the owner, 2026-11-30). The screen still blanks.
# Undo: systemctl unmask <the same targets>.
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target

# mbuffer smooths the stream between network and disk; syncoid uses it when
# both ends have it.
command -v mbuffer >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q mbuffer

zfs list "$parent" >/dev/null 2>&1 || zfs create -o canmount=off -o mountpoint=none "$parent"
# What syncoid needs to receive, keep in step (destroy pruned snapshots) and
# resume an interrupted receive (hold/release, receive:append).
zfs allow -u "$user" create,receive,destroy,mount,hold,release,userprop,canmount,mountpoint,compression,recordsize "$parent"

echo "ready: $user may receive into $parent"
zfs allow "$parent"
