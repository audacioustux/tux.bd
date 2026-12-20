#!/usr/bin/env bash
# Sent over verified root SSH. The normal boot path has no formatting code.
set -euo pipefail
volume=$1
key=$2
[[ $volume =~ ^vol-[0-9a-f]{17}$ && $key =~ ^AAAA[A-Za-z0-9+/]{64}$ ]]
grep -Fxq "volume=$volume" /etc/ec2-metadata/user-data
disk=/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${volume/-/}
[[ -b $disk ]] || { echo 'Wait for n9-volume to attach the disk.' >&2; exit 1; }
exec 9>/run/n9-initialize.lock
flock -n 9 || exit 1
blank() {
  local signatures devices
  signatures=$(wipefs --noheadings "$disk") || return 1
  devices=$(lsblk --noheadings --raw --output TYPE,MOUNTPOINT "$disk") || return 1
  [[ -z $signatures && $devices =~ ^disk[[:space:]]*$ ]] && ! mountpoint -q /srv/n9
}
blank || { echo 'Refusing a mounted, partitioned or signed device.' >&2; exit 1; }
systemctl stop n9-volume.service
blank || { echo 'Device changed; inspect it before proceeding.' >&2; exit 1; }
root=$(mktemp -d /run/n9-init.XXXXXXXX)
trap 'if mountpoint -q "$root"; then umount "$root"; fi; rmdir "$root"' EXIT
mkfs.ext4 -L n9 "$disk"
mount -o nodev,nosuid "$disk" "$root"
chmod 0755 "$root"
install -d -m0700 -o 1100 -g 1100 "$root/dev" "$root/dev/.ssh" "$root/dev/workspaces"
printf 'ssh-ed25519 %s\n' "$key" | install -m0600 -o 1100 -g 1100 /dev/stdin "$root/dev/.ssh/authorized_keys"
cat /proc/sys/kernel/random/uuid | install -m0644 /dev/stdin "$root/session"
printf '%s\n' "$volume" | install -m0644 /dev/stdin "$root/volume"
umount "$root"
systemctl start n9-volume.service
