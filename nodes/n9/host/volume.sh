# shellcheck shell=bash
# The launch template supplies only a disk ID. Never source user data or
# format a disk: initialize.sh is an explicit, one-time operator action.
set -euo pipefail
export LC_ALL=C
data=/etc/ec2-metadata/user-data
read -r line < "$data"
[[ $line =~ ^volume=(vol-[0-9a-f]{17})$ ]]
volume=${BASH_REMATCH[1]}
printf 'volume=%s\n' "$volume" | cmp -s - "$data"
disk=/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${volume/-/}

# The previous instance can still hold this disk. Each systemd retry checks
# the NVMe serial again before asking EC2 to attach it.
if [[ ! -b $disk ]]; then
  imds=http://169.254.169.254/latest
  token=$(curl -fsS -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' "$imds/api/token")
  instance=$(curl -fsS -H "X-aws-ec2-metadata-token: $token" "$imds/meta-data/instance-id")
  aws ec2 attach-volume --region eu-north-1 --instance-id "$instance" --volume-id "$volume" --device /dev/sdf
  udevadm wait --timeout=20 "$disk"
fi

[[ $(blkid -p -s TYPE -o value "$disk") == ext4 ]]
[[ $(blkid -p -s LABEL -o value "$disk") == n9 ]]
root=/srv/n9
if ! mountpoint -q "$root"; then
  mount -t ext4 -o nodev,nosuid "$disk" "$root"
  trap 'umount "$root"' EXIT
fi
findmnt -rn -M "$root" -S "$disk" -t ext4 -O rw,nodev,nosuid >/dev/null

# stat does not follow symlinks. Check ownership before reading either file;
# nothing below the user-writable home is read or executed here.
[[ $(stat -c %u:%g:%a:%F "$root") == 0:0:755:directory ]]
[[ $(stat -c %u:%g:%a:%F "$root/dev") == 1100:1100:700:directory ]]
for file in volume session; do
  [[ $(stat -c %u:%g:%a:%F "$root/$file") == '0:0:644:regular file' ]]
done
printf '%s\n' "$volume" | cmp -s - "$root/volume"
[[ $(<"$root/session") =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]
ln -s "$root/dev/.ssh/authorized_keys" /run/n9-volume/authorized_keys
trap - EXIT
