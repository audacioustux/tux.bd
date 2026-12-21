# shellcheck shell=bash
set -euo pipefail
export NIX_CONFIG='experimental-features = nix-command flakes' # the stock image has neither
id() { echo "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${1/-/}"; }
unit=$(id "$1") old=$(id "$2")
for _ in $(seq 60); do [ -e "$unit" ] && [ -e "$old" ] && break; sleep 2; done
udevadm settle
# The old disk's root: the file system labelled nixos on it.
root=
for part in "$old" "$old"-part*; do
  if [ -e "$part" ] && [ "$(blkid --output value --match-tag LABEL "$part" || true)" = nixos ]; then root=$part; fi
done
[ -n "$root" ] || { echo "no file system labelled nixos on $2" >&2; exit 1; }
mkdir -p /mnt/old /mnt/unit
mount -o ro "$root" /mnt/old
[ -d /mnt/old/var/lib/docker ] && [ -s /mnt/old/var/lib/spot/node ] || { echo "$2 holds no unit" >&2; exit 1; }
if [ -n "$(blkid --output value --match-tag TYPE "$unit" || true)" ]; then
  [ "$(blkid --output value --match-tag LABEL "$unit" || true)" = unit ] || { echo "$1 has a file system not labelled unit: left alone" >&2; exit 1; }
  mount -o ro "$unit" /mnt/unit
  served=$([ ! -e /mnt/unit/served ] || echo yes)
  umount /mnt/unit
  [ -z "$served" ] || { echo "$1 has served as the unit: left alone" >&2; exit 1; }
  echo "  $1 holds a copy from an earlier try: copying anew"
fi
mkfs.ext4 -q -F -L unit "$unit"
mount "$unit" /mnt/unit
nix shell nixpkgs#rsync --command rsync -aHAXS --numeric-ids --info=progress2 /mnt/old/var/lib/docker/ /mnt/unit/docker/
nix shell nixpkgs#rsync --command rsync -aHAXS --numeric-ids /mnt/old/var/lib/spot/ /mnt/unit/spot/
sync
umount /mnt/unit /mnt/old
