#!/bin/sh
# The spot units, from the laptop's admin account (README.md):
#   spot.sh setup               once: the admin key, the Cloudflare API token (hidden), the budget's email
#   spot.sh login               aws login --remote, with the pinned aws (the laptop's has no login)
#   spot.sh check               without credentials: the files are well formed, the system evaluates
#   spot.sh plan | apply | ...  OpenTofu, on this folder
#   spot.sh place               let `remote` (the developer account) use the units; sudo
#   spot.sh status              each unit's state and spot request
#   spot.sh start|stop NAME     by hand: `remote` starts them, and they stop themselves
#   spot.sh ssh NAME [COMMAND]  root on a unit's host, through the Instance Connect Endpoint
# OpenTofu's state (it holds secrets) and providers live in
# ~/.local/state/tux.bd/spot, AWS credentials come from `aws login`, and the
# rest from ~/.config/tux.bd: nothing of it in the repository.
set -eu
umask 077 # the state holds secrets
here=$(cd "$(dirname "$0")" && pwd)
case ${1:-} in '' | -h | --help) sed -n '2,13s/^# \{0,1\}//p' "$0" && exit ;; esac
# The tools, always from the units' nixpkgs (flake.lock): the laptop's own aws
# is older and has no `aws login`.
if [ -z "${SPOT_TOOLS:-}" ]; then
  SPOT_TOOLS=1 exec nix shell --inputs-from "$here" nixpkgs#opentofu nixpkgs#awscli2 nixpkgs#jq --command "$0" "$@"
fi
config=${XDG_CONFIG_HOME:-$HOME/.config}/tux.bd
state=${XDG_STATE_HOME:-$HOME/.local/state}/tux.bd/spot
user=dev # whose `remote` uses the units
export AWS_REGION=ap-south-1 # main.tf's region, for aws itself

die() { echo "$*" >&2; exit 1; }

with_aws() {
  credentials=$(aws configure export-credentials --format env) || die "AWS: log in first: task spot:login"
  eval "$credentials"
}

# A new account may run few spot vCPUs, or none: each unit takes 8 (main.tf).
quota() {
  q=L-34B43A08 # All Standard (A, C, D, H, I, M, R, T, Z) Spot Instance Requests
  have=$(aws service-quotas get-service-quota --service-code ec2 --quota-code $q --query Quota.Value --output text 2>/dev/null ||
    aws service-quotas get-aws-default-service-quota --service-code ec2 --quota-code $q --query Quota.Value --output text 2>/dev/null) ||
    have="unknown (AWS would not say)"
  echo "spot vCPUs this account may run in $AWS_REGION: ${have%.*}; each unit takes 8" >&2
}

tf() {
  [ -s "$config/cloudflare-token" ] && [ -s "$config/spot.env" ] || die "task spot:setup first"
  CLOUDFLARE_API_TOKEN=$(cat "$config/cloudflare-token")
  # shellcheck source=/dev/null # TF_VAR_alert_email, from setup
  . "$config/spot.env"
  TF_VAR_admin_key=$(cat "$HOME/.ssh/spot_admin.pub")
  export CLOUDFLARE_API_TOKEN TF_VAR_alert_email TF_VAR_admin_key TF_DATA_DIR="$state/providers"
  with_aws
  # A new unit's first start builds what GitHub has.
  git -C "$here" fetch --quiet origin main
  TF_VAR_revision=$(git -C "$here" rev-parse origin/main)
  export TF_VAR_revision
  git -C "$here" cat-file -e "$TF_VAR_revision:roles/spot/flake.nix" 2>/dev/null ||
    echo "note: origin/main has no roles/spot yet, so a new unit could not build: push before apply" >&2
  mkdir -p "$state" && chmod 700 "$state"
  tofu -chdir="$here" init -input=false -backend-config="path=$state/terraform.tfstate" >/dev/null
  case $1 in plan | apply) quota ;; esac
  tofu -chdir="$here" "$@"
}

# A unit's instance, by its name.
instance() {
  [ -n "${1:-}" ] || die "which unit? such as n7"
  id=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=$1" "Name=tag:tux.bd,Values=roles/spot" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'Reservations[].Instances[].InstanceId' --output text)
  [ -n "$id" ] || die "no unit $1"
  echo "$id"
}

# Root on a machine's host by its instance id, through the Instance Connect Endpoint.
admin() {
  id=$1
  shift
  ssh -i "$HOME/.ssh/spot_admin" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o "HostKeyAlias=spot-$id" \
    -o ConnectTimeout=30 -o "ProxyCommand=aws ec2-instance-connect open-tunnel --instance-id $id" "root@$id" "$@"
}

# A unit that is a group's machine (group.tf): its group's name, or nothing.
group() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "spot-$1" \
    --query 'AutoScalingGroups[0].AutoScalingGroupName' --output text | grep -v '^None$' || true
}

# Into the developer's home: stdin to FILE, with MODE, whole or not at all.
put() {
  sudo -u "$user" sh -c 'umask 077 && mkdir -p "${1%/*}" && cat > "$1.new" && chmod "$2" "$1.new" && mv "$1.new" "$1"' put "$1" "$2"
}

place() {
  home=$(getent passwd "$user" | cut -d: -f6)
  remote=$home/.local/share/remote
  sudo -u "$user" test -s "$remote/address" || die "$user has no $remote/address: set up remote first (../remote)"
  out=$(tf output -json) # holds secrets: never shown
  region=$(echo "$out" | jq -r .region.value)
  echo "$out" | jq -r '.pool_access.value | "TUNNEL_SERVICE_TOKEN_ID=\(.id)\nTUNNEL_SERVICE_TOKEN_SECRET=\(.secret)"' | put "$home/.ssh/pool-access.env" 600
  echo "$out" | jq -r '.wake_key.value | "AWS_ACCESS_KEY_ID=\(.id)\nAWS_SECRET_ACCESS_KEY=\(.secret)"' | put "$remote/wake.env" 600
  names=$(echo "$out" | jq -er '.units.value | keys[]') || die "no units in the state: apply first"
  # The developer's service that keeps NAME's ssh on 127.0.0.1:PORT, through Cloudflare.
  forward() {
    put "$home/.config/systemd/user/remote-$1.service" 644 <<UNIT
# The path \`remote\` takes to $1, on a spot unit (tux.bd roles/spot): written by spot.sh place.
[Unit]
Description=$1's ssh, through Cloudflare, on 127.0.0.1:$3
[Service]
EnvironmentFile=%h/.ssh/pool-access.env
ExecStart=/run/current-system/sw/bin/cloudflared access tcp --hostname $2 --url 127.0.0.1:$3
Restart=always
RestartSec=10
[Install]
WantedBy=default.target
UNIT
  }
  for name in $names; do
    unit() { echo "$out" | jq -r --arg n "$name" ".units.value[\$n].$1"; }
    known() { { sudo -u "$user" grep -v "^$1 " "$remote/known_hosts" || true; echo "$1 $(unit host_key)"; } | put "$remote/known_hosts" 644; }
    port=$((2200 + ${name#n}))
    first=
    sudo -u "$user" test -e "$home/.config/systemd/user/remote-$name.service" || first=1
    forward "$name" "$(unit hostname)" "$port"
    if [ "$(unit group)" != null ]; then
      put "$remote/wake/$name" 755 <<WAKE
#!/bin/sh
# Starts $name, a spot unit that is its group's machine (tux.bd roles/spot,
# group.tf), when runs wait and no worker has room: \`remote\` runs it. Written
# by spot.sh place. The key in wake.env may set the units' groups' size and read
# how that went, nothing else. AWS tries each type the group allows; a launch
# it could not make shows as a failed activity, and ends this non-zero, so that
# \`remote\` stops waiting for the unit. The group keeps trying: a machine that
# comes later takes what then waits, or rests after 17 idle minutes.
set -a
. "\${0%/*}/../wake.env"
asg() { aws autoscaling "\$@" --region $region --output text; }
before=\$(asg describe-scaling-activities --auto-scaling-group-name $(unit group) --max-items 1 --query 'Activities[0].ActivityId')
tries=0
while [ "\$tries" -lt 30 ]; do
  # Again each time: a machine ending as this began lowers the size after it.
  asg set-desired-capacity --auto-scaling-group-name $(unit group) --desired-capacity 1 || exit
  n=\$(asg describe-auto-scaling-groups --auto-scaling-group-names $(unit group) \\
    --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService' || starts_with(LifecycleState, 'Pending')])") || n=
  case \$n in [1-9]*) exit 0 ;; esac
  # shellcheck disable=SC2046 # two words: its id and how it went
  set -- \$(asg describe-scaling-activities --auto-scaling-group-name $(unit group) --max-items 1 --query 'Activities[0].[ActivityId,StatusCode]')
  if [ "\${1:-}" != "\$before" ] && [ "\${2:-}" = Failed ]; then
    asg describe-scaling-activities --auto-scaling-group-name $(unit group) --max-items 1 --query 'Activities[0].StatusMessage' >&2
    exit 1
  fi
  tries=\$((tries + 1))
  sleep 10
done
# Still trying after five minutes: \`remote\` waits for it as for any start.
WAKE
    else
      put "$remote/wake/$name" 755 <<WAKE
#!/bin/sh
# Starts $name, a spot unit (tux.bd roles/spot), when runs wait and no worker
# has room: \`remote\` runs it. Written by spot.sh place. The key in wake.env
# may start the units and do nothing else. A unit still stopping (its own stop
# or AWS's) cannot start yet: asked again for up to three minutes. Any other
# refusal, such as no spot capacity in its zone, ends it, and \`remote\` stops
# waiting for the unit.
set -a
. "\${0%/*}/../wake.env"
tries=0
until out=\$(aws ec2 start-instances --region $region --instance-ids $(unit instance) --output text 2>&1); do
  rc=\$?
  tries=\$((tries + 1))
  echo "\$out" >&2
  case \$out in
    *IncorrectSpotRequestState* | *IncorrectInstanceState*) [ "\$tries" -lt 12 ] || exit "\$rc"; sleep 15 ;;
    *) exit "\$rc" ;;
  esac
done
echo "\$out"
WAKE
    fi
    known "$name"
    # Into the workers every project uses, once: which serve them after that is
    # the developer's to change, and a placement again keeps it.
    if [ -n "$first" ] && ! sudo -u "$user" grep -q "^$name " "$remote/address"; then
      { sudo -u "$user" awk 1 "$remote/address"; echo "$name vscode@127.0.0.1 $port"; } | put "$remote/address" 644
    fi
    services=remote-$name.service
    # Its lanes (lanes.json): each its own name and port, with the unit's host key
    # and wake. In no list of workers here: a project that uses one names it in a
    # folder of its own (../remote, REMOTE_HOME).
    for lane in $(echo "$out" | jq -r --arg n "$name" '.units.value[$n].lanes // {} | keys[]'); do
      at() { echo "$out" | jq -r --arg n "$name" --arg l "$lane" ".units.value[\$n].lanes[\$l].$1"; }
      forward "$name-$lane" "$(at hostname)" "$(at port)"
      sudo -u "$user" ln -sfn "$name" "$remote/wake/$name-$lane"
      known "$name-$lane"
      services="$services remote-$name-$lane.service"
      echo "$name-$lane: on 127.0.0.1:$(at port) for $user, as: $name-$lane vscode@127.0.0.1 $(at port)"
    done
    sudo systemctl --user --machine "$user@" daemon-reload
    # shellcheck disable=SC2086 # one word a service
    sudo systemctl --user --machine "$user@" enable --now $services
    echo "$name: on 127.0.0.1:$port for $user, woken by $remote/wake/$name"
  done
  echo "remote --status (as $user) lists them: asleep until runs wait with no room elsewhere"
}

# An image of the units' system at origin/main (group.nix), for the units that
# are a group's machine: a machine of the stock image builds the system for its
# next start and powers off (image-data.sh), and its disk becomes the image. Once
# per revision, about ten minutes and a few cents; the newest three are kept.
image() {
  git -C "$here" fetch --quiet origin main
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

# Moves a unit onto its group (../../docs/plan-stable-spot.md, step 2), after the
# apply that made its volume, empty. Its old machine, if it runs, is drained (held
# as idle.sh holds it) and stopped by the user, so that its persistent request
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
    admin "$old" bash -s <<'DRAIN'
set -euo pipefail
systemctl stop idle.timer idle.service
jq() { nix shell nixpkgs#jq --command jq "$@"; } # not on the host's own path
node=$(cat /var/lib/spot/node)
home=/var/lib/docker/volumes/${node}_home/_data
slots=$home/.config/remote/slots
if [ -d "${slots%/*}" ] && [ ! -s /var/lib/spot/held ]; then
  was=$(cat "$slots" 2>/dev/null) || was=
  [ "${was:-0}" != 0 ] || was=8
  echo "$was" > /var/lib/spot/held
fi
[ ! -d "${slots%/*}" ] || echo 0 > "$slots"
# Until nothing runs or waits there; a devbox that cannot say for five minutes is
# taken as drained (what still runs ends with 69, for `remote --again`).
mute=0
while [ "$mute" -lt 10 ]; do
  devbox=$(docker ps --quiet --filter "label=com.docker.compose.project=$node" --filter label=com.docker.compose.service=devbox)
  [ -n "$devbox" ] || break
  n=$(docker exec --env HOME=/home/vscode --env SSH_ORIGINAL_COMMAND=room "${devbox%%$'\n'*}" remote-serve | jq -e '.running + .waiting') || n=
  case $n in
  0) break ;;
  '' | *[!0-9]*) mute=$((mute + 1)) ;;
  *) mute=0; echo "  $n running or waiting" ;;
  esac
  sleep 30
done
DRAIN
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
  # that has served as the unit (group.nix marks it) is never touched.
  admin "$helper" bash -s "$volume" "$copy" <<'COPY'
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
COPY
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

setup() {
  mkdir -p "$config" && chmod 700 "$config"
  key=$HOME/.ssh/spot_admin # root on the units' hosts (task spot:ssh)
  [ -s "$key" ] || ssh-keygen -q -t ed25519 -N "" -C "laptop admin to the spot units" -f "$key"
  if [ ! -s "$config/cloudflare-token" ]; then
    echo "A Cloudflare API token for audacioustux.com's account (README.md lists what it may do)."
    printf "token (hidden): "
    stty -echo; read -r token; stty echo; echo
    [ -n "$token" ] || die "nothing written"
    (umask 077 && printf %s "$token" > "$config/cloudflare-token")
    printf 'header = "Authorization: Bearer %s"\n' "$token" |
      curl -s -K - https://api.cloudflare.com/client/v4/user/tokens/verify | jq -r '"Cloudflare says: " + (.result.status // "not a valid token")'
  fi
  if [ ! -s "$config/spot.env" ]; then
    printf "the email for the AWS budget's warnings: "
    read -r email
    (umask 077 && printf 'TF_VAR_alert_email=%s\n' "$email" > "$config/spot.env")
  fi
  echo "set up: $config"
}

check() {
  data=$(mktemp -d)
  trap 'rm -rf "$data"' EXIT
  export TF_DATA_DIR="$data"
  tofu -chdir="$here" init -backend=false -input=false >/dev/null
  tofu -chdir="$here" fmt -check -diff
  tofu -chdir="$here" validate
  for system in unit unit-group; do
    nix eval --raw "$here#nixosConfigurations.$system.config.system.build.toplevel.drvPath" >/dev/null
  done
  echo "spot: well formed, and the units' systems evaluate"
}

case ${1:-} in
setup) setup ;;
login)
  aws login --remote
  aws sts get-caller-identity --query Arn --output text
  ;;
check) check ;;
place) place ;;
status)
  with_aws
  # shellcheck disable=SC2016 # JMESPath, not the shell
  aws ec2 describe-instances --filters "Name=tag:tux.bd,Values=roles/spot" --output table \
    --query 'Reservations[].Instances[].{unit: Tags[?Key==`Name`]|[0].Value, state: State.Name, zone: Placement.AvailabilityZone, since: LaunchTime, instance: InstanceId}'
  # every spot request in the region not yet closed: after a unit is removed, none of its may be left
  aws ec2 describe-spot-instance-requests --filters "Name=state,Values=open,active,disabled" --output table \
    --query 'SpotInstanceRequests[].{instance: InstanceId, request: State, status: Status.Code}'
  # shellcheck disable=SC2016 # JMESPath, not the shell
  aws autoscaling describe-auto-scaling-groups --filters "Name=tag:tux.bd,Values=roles/spot" --output table \
    --query 'AutoScalingGroups[].{group: AutoScalingGroupName, size: DesiredCapacity, machines: length(Instances)}'
  ;;
start | stop)
  with_aws
  [ -n "${2:-}" ] || die "which unit? such as n7"
  if g=$(group "$2") && [ -n "$g" ]; then
    size=0
    [ "$1" = stop ] || size=1
    aws autoscaling set-desired-capacity --auto-scaling-group-name "$g" --desired-capacity "$size"
    echo "$g: size $size"
  else
    aws ec2 "$1-instances" --instance-ids "$(instance "$2")" --output text
  fi
  ;;
ssh)
  with_aws
  id=$(instance "${2:-}")
  shift 2
  admin "$id" "$@"
  ;;
image)
  with_aws
  image
  ;;
migrate)
  with_aws
  migrate "${2:-}"
  ;;
*) tf "$@" ;;
esac
