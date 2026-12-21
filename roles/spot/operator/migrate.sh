# shellcheck shell=sh
# Sourced by spot.sh.

# Moves a unit onto its group (../../../docs/plan-stable-spot.md, step 2), after the
# apply that made its volume, empty. Its old machine, if it runs, is drained (held
# as ../idle.sh holds it) and stopped by the user, so that its persistent request
# cannot start it again. Its disk is then copied by a snapshot, never touched:
# the old machine stays the way back, and its type need not have capacity. A
# small machine in the unit's zone copies Docker's data and the unit's identity
# from the snapshot's volume to the unit's, labelled `unit`, and is ended.
migrate() {
  name=$1
  [ -n "$name" ] || die "which unit? such as n8"
  out=$(tf output -json) # holds secrets: never shown
  volume=$(echo "$out" | jq -r --arg n "$name" '.units.value[$n].volume // empty')
  old=$(echo "$out" | jq -r --arg n "$name" '.units.value[$n].old // empty')
  [ -n "$volume" ] && [ -n "$old" ] || die "$name is not being moved: set group = true for it (instance stays true), and apply"
  on=$(aws ec2 describe-volumes --volume-ids "$volume" --query 'Volumes[0].Attachments[0].InstanceId' --output text)
  [ "$on" = None ] || die "$volume is on $on: $name's group serves already, or a copy was cut short (end that machine first)"
  zone=$(aws ec2 describe-volumes --volume-ids "$volume" --query 'Volumes[0].AvailabilityZone' --output text)
  if [ "$(aws ec2 describe-instances --instance-ids "$old" --query 'Reservations[0].Instances[0].State.Name' --output text)" = running ]; then
    echo "$name: draining its old machine; what runs there ends as it would"
    admin "$old" bash -s < "${here:?}/operator/drain.sh"
    aws ec2 stop-instances --instance-ids "$old" --output text >/dev/null
  fi
  aws ec2 wait instance-stopped --instance-ids "$old"
  status=$(aws ec2 describe-spot-instance-requests --filters "Name=instance-id,Values=$old" --query 'SpotInstanceRequests[0].Status.Code' --output text)
  [ "$status" = instance-stopped-by-user ] || die "$old's spot request says $status, not instance-stopped-by-user: AWS could start it again; stop it by hand (task spot:stop -- $name-old) first"

  # The copy: a snapshot of the old disk, a volume of it, and a machine to copy
  # with. A try cut short (an AWS login lasts about an hour) leaves the
  # snapshot, which the next try takes if the old machine has not run since;
  # its volume and machine are ended here first.
  for leftover in $(aws ec2 describe-instances --filters "Name=tag:Name,Values=$name-copy" Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceId' --output text); do
    echo "$name: ending $leftover, left by an earlier try"
    aws ec2 terminate-instances --instance-ids "$leftover" --output text >/dev/null
    aws ec2 wait instance-terminated --instance-ids "$leftover"
  done
  for leftover in $(aws ec2 describe-volumes --filters "Name=tag:Name,Values=$name-copy" Name=status,Values=available --query 'Volumes[].VolumeId' --output text); do
    echo "$name: removing $leftover, left by an earlier try"
    aws ec2 delete-volume --volume-id "$leftover"
  done
  snapshot='' copy='' helper=''
  trap 'cleanup' EXIT
  trap 'exit 130' INT TERM HUP
  disk=$(aws ec2 describe-instances --instance-ids "$old" --query 'Reservations[0].Instances[0].[RootDeviceName, BlockDeviceMappings]' --output json |
    jq -r '.[0] as $root | .[1][] | select(.DeviceName == $root) | .Ebs.VolumeId')
  tags="{Key=Name,Value=$name-copy},{Key=tux.bd,Value=roles/spot}"
  ran=$(aws ec2 describe-instances --instance-ids "$old" --query 'Reservations[0].Instances[0].LaunchTime' --output text)
  snapshot=$(aws ec2 describe-snapshots --owner-ids self --filters "Name=volume-id,Values=$disk" "Name=tag:Name,Values=$name-copy" Name=status,Values=pending,completed \
    --query 'Snapshots[].[SnapshotId, StartTime]' --output json | jq -r --arg ran "$ran" 'map(select(.[1] > $ran)) | sort_by(.[1]) | last | .[0] // empty')
  if [ -n "$snapshot" ]; then
    echo "$name: taking $snapshot, of its old disk since it last ran"
  else
    snapshot=$(aws ec2 create-snapshot --volume-id "$disk" --description "$name's old disk, for spot.sh migrate" \
      --tag-specifications "ResourceType=snapshot,Tags=[$tags]" --query SnapshotId --output text)
    echo "$name: snapshot $snapshot of its old disk; a first one can take half an hour"
  fi
  for _ in $(seq 360); do
    state=$(aws ec2 describe-snapshots --snapshot-ids "$snapshot" --query 'Snapshots[0].State' --output text)
    [ "$state" = pending ] || break
    sleep 20
  done
  [ "$state" = completed ] || die "$snapshot is $state"
  copy=$(aws ec2 create-volume --snapshot-id "$snapshot" --availability-zone "$zone" --volume-type gp3 \
    --tag-specifications "ResourceType=volume,Tags=[$tags]" --query VolumeId --output text)
  aws ec2 wait volume-available --volume-ids "$copy"
  stock=$(aws ec2 describe-images --owners 427812963091 --filters 'Name=name,Values=nixos/26.05*' 'Name=architecture,Values=arm64' \
    --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text)
  subnet=$(aws ec2 describe-subnets --filters "Name=availability-zone,Values=$zone" Name=default-for-az,Values=true --query 'Subnets[0].SubnetId' --output text)
  group=$(aws ec2 describe-security-groups --filters Name=group-name,Values=spot-unit --query 'SecurityGroups[0].GroupId' --output text)
  for type in m8g.large m7g.large c8g.large c7g.large; do
    helper=$(aws ec2 run-instances --image-id "$stock" --instance-type "$type" --subnet-id "$subnet" --security-group-ids "$group" \
      --key-name spot-admin --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1 --instance-initiated-shutdown-behavior terminate \
      --tag-specifications "ResourceType=instance,Tags=[$tags]" --query 'Instances[0].InstanceId' --output text) && break
  done
  [ -n "$helper" ] || die "no machine to copy with in $zone"
  echo "$name: copying on $helper ($type, on demand, a few cents)"
  aws ec2 wait instance-running --instance-ids "$helper"
  aws ec2 attach-volume --volume-id "$copy" --instance-id "$helper" --device /dev/sdg --output text >/dev/null
  aws ec2 attach-volume --volume-id "$volume" --instance-id "$helper" --device /dev/sdf --output text >/dev/null
  aws ec2 wait volume-in-use --volume-ids "$copy" "$volume"
  for _ in $(seq 30); do admin "$helper" true 2>/dev/null && break; sleep 10; done
  # Made anew at each try: a copy from a try cut short is not trusted, and one
  # that has served as the unit (../group.nix marks it) is never touched.
  admin "$helper" bash -s "$volume" "$copy" < "$here/operator/copy.sh"
  aws ec2 detach-volume --volume-id "$volume" --output text >/dev/null
  aws ec2 wait volume-available --volume-ids "$volume"
  echo "$name: moved to $volume; its old machine $old is stopped, the way back. Next: task spot:place, then a run (or task spot:start -- $name) wakes it"
}

# What migrate made for the copy: ended, whether the copy went well or not;
# the snapshot only when the copy is done (a next try takes it).
cleanup() {
  status=$?
  [ -z "${helper:-}" ] || {
    aws ec2 terminate-instances --instance-ids "$helper" --output text >/dev/null
    aws ec2 wait instance-terminated --instance-ids "$helper"
  }
  [ -z "${copy:-}" ] || {
    aws ec2 wait volume-available --volume-ids "$copy" && aws ec2 delete-volume --volume-id "$copy"
  }
  if [ -n "${snapshot:-}" ]; then
    if [ "$status" = 0 ]; then
      aws ec2 delete-snapshot --snapshot-id "$snapshot"
    else
      echo "$snapshot is kept for the next try (task spot:migrate -- $name), which takes it" >&2
    fi
  fi
}
