#!/bin/sh
# shellcheck source-path=SCRIPTDIR
set -eu
umask 077 # the state holds secrets
here=$(cd "$(dirname "$0")" && pwd)
case ${1:-} in '' | -h | --help) exec cat "$here/operator/usage.txt" ;; esac

# The tools, always from the units' nixpkgs (flake.lock): the laptop's own aws
# is older and has no `aws login`.
if [ -z "${SPOT_TOOLS:-}" ]; then
  SPOT_TOOLS=1 exec nix shell --inputs-from "$here" nixpkgs#opentofu nixpkgs#awscli2 nixpkgs#jq --command "$0" "$@"
fi
config=${XDG_CONFIG_HOME:-$HOME/.config}/tux.bd
state=${XDG_STATE_HOME:-$HOME/.local/state}/tux.bd/spot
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

# shellcheck disable=SC1091 # The operator scripts are checked separately.
case ${1:-} in
setup) setup ;;
login)
  aws login --remote
  aws sts get-caller-identity --query Arn --output text
  ;;
check) check ;;
place)
  . "$here/operator/place.sh"
  place
  ;;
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
  . "$here/operator/image.sh"
  image
  ;;
migrate)
  with_aws
  . "$here/operator/migrate.sh"
  migrate "${2:-}"
  ;;
*) tf "$@" ;;
esac
