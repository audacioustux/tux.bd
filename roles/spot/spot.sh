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
  nix eval --raw "$here#nixosConfigurations.unit.config.system.build.toplevel.drvPath" >/dev/null
  echo "spot: well formed, and the units' system evaluates"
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
  ;;
start | stop)
  with_aws
  aws ec2 "$1-instances" --instance-ids "$(instance "${2:-}")" --output text
  ;;
ssh)
  with_aws
  id=$(instance "${2:-}")
  shift 2
  exec ssh -i "$HOME/.ssh/spot_admin" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o "HostKeyAlias=spot-$id" \
    -o "ProxyCommand=aws ec2-instance-connect open-tunnel --instance-id $id" "root@$id" "$@"
  ;;
*) tf "$@" ;;
esac
