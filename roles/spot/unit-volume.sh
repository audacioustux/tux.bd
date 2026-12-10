# shellcheck shell=bash
# Attaches this unit's own volume (group.nix). User data names it (volume=vol-...);
# a machine AWS took back may hold it a few minutes more. One that cannot have it
# in ten minutes ends itself: without its volume a machine is not the unit.
# Ending it is tried for five minutes; past that, CloudWatch rests the group.
end() {
  echo "$1: ending this machine" >&2
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    spot-end && exit 1
    sleep 30
  done
  exit 1
}
imds=http://169.254.169.254/latest
fetch() { curl --fail --silent --show-error --retry 10 --retry-connrefused --retry-delay 2 "$@"; }
token=$(fetch --request PUT --header 'X-aws-ec2-metadata-token-ttl-seconds: 900' "$imds/api/token") || end "no metadata service"
get() { fetch --header "X-aws-ec2-metadata-token: $token" "$imds/$1"; }
volume=$(get user-data | sed -n 's/^volume=//p') || volume=
[[ $volume =~ ^vol-[0-9a-f]+$ ]] || end "no volume=vol-... in user data"
instance=$(get meta-data/instance-id)
AWS_REGION=$(get meta-data/placement/region)
export AWS_REGION
device=/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${volume/-/} # its NVMe serial
deadline=$((SECONDS + 600))
until [ -e "$device" ]; do
  on=$(aws ec2 describe-volumes --volume-ids "$volume" --query 'Volumes[0].Attachments[0].InstanceId' --output text) || on=unknown
  case $on in
  None) aws ec2 attach-volume --volume-id "$volume" --instance-id "$instance" --device /dev/sdf --output text || true ;;
  "$instance") ;; # on its way
  *) echo "$volume is still on $on; waiting for it" ;;
  esac
  [ "$SECONDS" -lt "$deadline" ] || end "no $volume in ten minutes"
  sleep 5
done
udevadm settle
label=$(blkid --output value --match-tag LABEL "$(readlink -f "$device")") || label=
[ "$label" = unit ] || end "$volume has no file system labelled unit (spot.sh migrate makes it)"
echo "$volume attached"
