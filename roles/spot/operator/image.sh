# shellcheck shell=sh
# Sourced by spot.sh.

# An image of the units' system at origin/main (../group.nix), for the units that
# are a group's machine: a machine of the stock image builds the system for its
# next start and powers off (../image-data.sh), and its disk becomes the image. Once
# per revision, about ten minutes and a few cents; the newest three are kept.
image() {
  git -C "${here:?}" fetch --quiet origin main
  rev=$(git -C "$here" rev-parse origin/main)
  git -C "$here" cat-file -e "$rev:roles/spot/group.nix" 2>/dev/null || die "origin/main has no roles/spot/group.nix: push first"
  name=tux-unit-$(echo "$rev" | cut -c1-12)
  # shellcheck disable=SC2046 # two words: its id and state
  set -- $(aws ec2 describe-images --owners self --filters "Name=name,Values=$name" --query 'Images[0].[ImageId, State]' --output text)
  case ${2:-} in
  '') ;;
  available) echo "$name: $1, made already"; return 0 ;;
  pending) die "$name: $1 is being made still; task spot:image again when it is available" ;;
  *) die "$name: $1 is $2; deregister it (and its snapshot) before making it again" ;;
  esac
  # shellcheck disable=SC2016 # JMESPath, not the shell
  stock=$(aws ec2 describe-images --owners 427812963091 --filters 'Name=name,Values=nixos/26.05*' 'Name=architecture,Values=arm64' \
    --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text)
  root=$(aws ec2 describe-images --image-ids "$stock" --query 'Images[0].RootDeviceName' --output text)
  group=$(aws ec2 describe-security-groups --filters Name=group-name,Values=spot-unit --query 'SecurityGroups[0].GroupId' --output text)
  data=$(mktemp)
  builder= # ended with this script, however it ends, unless kept on purpose
  trap 'rm -f "$data"; [ -z "$builder" ] || aws ec2 terminate-instances --instance-ids "$builder" --output text >/dev/null' EXIT
  trap 'exit 130' INT TERM HUP
  sed "s/@revision@/$rev/g" "$here/image-data.sh" > "$data"
  id=
  for type in m8g.large m7g.large c8g.large c7g.large; do
    id=$(aws ec2 run-instances --image-id "$stock" --instance-type "$type" --security-group-ids "$group" \
      --block-device-mappings "DeviceName=$root,Ebs={VolumeSize=16,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}" \
      --instance-initiated-shutdown-behavior stop --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1 \
      --user-data "file://$data" --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=unit-image},{Key=tux.bd,Value=roles/spot}]" \
      --query 'Instances[0].InstanceId' --output text) && break
  done
  [ -n "$id" ] || die "no machine to build the image on"
  builder=$id
  echo "$name: building on $id ($type); about ten minutes"
  state=
  for _ in $(seq 240); do
    state=$(aws ec2 describe-instances --instance-ids "$id" --query 'Reservations[0].Instances[0].State.Name' --output text)
    [ "$state" != stopped ] || break
    sleep 15
  done
  # What it said on its console: AWS posts that some minutes after it stops
  # (more than five, 2026-12-11).
  console=$(mktemp)
  said=
  for _ in $(seq 60); do
    aws ec2 get-console-output --instance-id "$id" --query Output --output text > "$console" 2>/dev/null || true
    said=$(grep -ao 'unit-image: [a-z]* *[0-9a-f]*' "$console" | tail -n 1) || said=
    [ -z "$said" ] || break
    sleep 20
  done
  if [ "$said" != "unit-image: built $rev" ]; then
    echo "what it said:" >&2
    { grep -a 'unit-image' "$console" || tail -n 25 "$console"; } | tr -d '\r' >&2
  fi
  rm -f "$console"
  [ "$state" = stopped ] && [ "$said" = "unit-image: built $rev" ] ||
    die "$name: not made (${said:-no word from $id}; $state); its machine is ended"

  ami=$(aws ec2 create-image --instance-id "$id" --name "$name" --description "tux.bd roles/spot unit-group at $rev" \
    --tag-specifications "ResourceType=image,Tags=[{Key=tux.bd,Value=roles/spot},{Key=revision,Value=$rev}]" \
    "ResourceType=snapshot,Tags=[{Key=tux.bd,Value=roles/spot},{Key=Name,Value=$name}]" --query ImageId --output text)
  for _ in $(seq 120); do
    state=$(aws ec2 describe-images --image-ids "$ami" --query 'Images[0].State' --output text)
    [ "$state" = pending ] || break
    sleep 15
  done
  if [ "$state" != available ]; then
    builder= # its disk is the image's source: kept, stopped
    die "$name: $ami is $state after half an hour; its machine $id is kept, stopped, until it is available"
  fi
  echo "$name: $ami"
  # The newest three are kept, and any a unit's template starts; an older one
  # goes with its snapshot.
  used=
  for template in $(aws ec2 describe-launch-templates --filters 'Name=launch-template-name,Values=spot-*' --query 'LaunchTemplates[].LaunchTemplateId' --output text); do
    # shellcheck disable=SC2016 # AWS's name for a version, not the shell's
    used="$used $(aws ec2 describe-launch-template-versions --launch-template-id "$template" --versions '$Latest' '$Default' \
      --query 'LaunchTemplateVersions[].LaunchTemplateData.ImageId' --output text | tr '\t\n' '  ')"
  done
  # shellcheck disable=SC2016 # JMESPath, not the shell
  aws ec2 describe-images --owners self --filters 'Name=name,Values=tux-unit-*' 'Name=tag:tux.bd,Values=roles/spot' \
    --query 'sort_by(Images, &CreationDate)[:-3].[ImageId, BlockDeviceMappings[0].Ebs.SnapshotId]' --output text |
    while read -r old snapshot; do
      case " $used " in *" $old "*) continue ;; esac
      aws ec2 deregister-image --image-id "$old" && aws ec2 delete-snapshot --snapshot-id "$snapshot" && echo "removed $old, older than the newest three"
    done
  echo "next: task spot:apply, so that the groups' templates start it"
}
