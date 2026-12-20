#!/usr/bin/env bash
# Invoke through task n9:… from the operator account, not from an agent or runner.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
die() { echo "$*" >&2; exit 1; }
case ${1:-} in
  check)
    TF_DATA_DIR=$(mktemp -d); export TF_DATA_DIR
    trap 'rm -rf -- "$TF_DATA_DIR"' EXIT
    tofu init -backend=false -input=false -lockfile=readonly >/dev/null
    tofu fmt -check -diff
    tofu validate
    tofu test
    shellcheck ./*.sh
    nix eval --raw "path:$PWD#nixosConfigurations.n9.config.system.build.toplevel.drvPath" --no-write-lock-file
    echo
    exit ;;
  image|plan|apply|initialize|profile|ssh|attach|web|token|status) ;;
  *) echo 'Usage: n9.sh check|image|plan|apply|initialize|profile|ssh|attach|web|token|status'; exit 2 ;;
esac

config=${XDG_CONFIG_HOME:-$HOME/.config}/tux.bd/n9
state=${XDG_STATE_HOME:-$HOME/.local/state}/tux.bd/n9
mkdir -p "$state"; chmod 700 "$state"
export AWS_REGION=eu-north-1 AWS_DEFAULT_REGION=eu-north-1 AWS_PAGER='' AWS_PROFILE=${AWS_PROFILE:-tickify}
account=$(<"$config/account")
[[ $account =~ ^[0-9]{12}$ && $(aws sts get-caller-identity --query Account --output text) == "$account" ]] || die 'Wrong AWS account.'

# Keep the entire provider directory, state and backups out of the checkout.
export TF_DATA_DIR="$state/providers" TF_VAR_account_id="$account"
init() { tofu init -lockfile=readonly -input=false -backend-config="path=$state/terraform.tfstate" >/dev/null; }
if [[ $1 == plan || $1 == apply || $1 == image ]]; then
  subnet=$(aws ec2 describe-subnets --filters Name=default-for-az,Values=true Name=availability-zone,Values=eu-north-1c --output json)
  N9_SUBNET=$(jq -er '.Subnets | select(length == 1) | .[0].SubnetId' <<<"$subnet")
  N9_VPC=$(jq -er '.Subnets[0].VpcId' <<<"$subnet")
  export N9_SUBNET N9_VPC
  if [[ $1 == image ]]; then exec ./image.sh; fi

  ssh-keygen -lf "$config/admin.pub" >/dev/null
  TF_VAR_admin_key=$(<"$config/admin.pub"); export TF_VAR_admin_key
  vars=$config/host.tfvars.json
  jq -e 'keys - ["ami_id","existing_endpoint","running"] == [] and (.ami_id | type == "string") and
    (.running | type == "boolean")' "$vars" >/dev/null || die "Check ami_id and explicit running flag in $vars"
  if jq -e '.existing_endpoint != null' "$vars" >/dev/null; then
    endpoint=$(jq -er .existing_endpoint.id "$vars")
    sg=$(jq -er .existing_endpoint.security_group_id "$vars")
    interfaces=$(aws ec2 describe-instance-connect-endpoints --instance-connect-endpoint-ids "$endpoint" --output json |
      jq -ec --arg vpc "$N9_VPC" --arg sg "$sg" '.InstanceConnectEndpoints[0] | select(.VpcId == $vpc and
        .State == "create-complete" and .PreserveClientIp == false and .SecurityGroupIds == [$sg]) |
        .NetworkInterfaceIds | select(length > 0) | sort') || die 'Existing endpoint is not ready or its VPC or security group differs.'
    aws ec2 describe-network-interfaces --filters "Name=group-id,Values=$sg" --output json |
      jq -e --argjson expected "$interfaces" '([.NetworkInterfaces[].NetworkInterfaceId] | sort) == $expected' >/dev/null || die 'Endpoint security group is shared with another interface.'
    # Before the first apply there is no n9 security group. Require a known outbound path.
    cidr=$(jq -er '.Subnets[0].CidrBlock' <<<"$subnet")
    aws ec2 describe-security-groups --group-ids "$sg" --output json |
      jq -e --arg cidr "$cidr" 'any(.SecurityGroups[0].IpPermissionsEgress[];
        (.IpProtocol == "-1" or (.IpProtocol == "tcp" and .FromPort <= 22 and .ToPort >= 22)) and
        any(.IpRanges[]; .CidrIp == $cidr or .CidrIp == "0.0.0.0/0"))' >/dev/null || die 'Cannot confirm endpoint SSH egress to the n9 subnet.'
  fi
  init
  exec tofu "$1" -var-file="$vars"
fi

init
connection=$(tofu output -json connection)
endpoint=$(jq -er .endpoint <<<"$connection")
volume=$(jq -er .volume <<<"$connection")
[[ $endpoint =~ ^eice-[0-9a-f]{17}$ && $volume =~ ^vol-[0-9a-f]{17}$ && $(jq -r .group <<<"$connection") == n9 ]] || die 'Unexpected n9 state.'
id=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names n9 --output json |
  jq -er '[.AutoScalingGroups[].Instances[] | select(.LifecycleState=="InService")] | select(length==1) | .[0].InstanceId') || die 'No single in-service n9 instance.'
[[ $id =~ ^i-[0-9a-f]{17}$ ]] || die 'Invalid instance ID.'
known=$state/$id.pub
if [[ ! -s $known ]]; then
  tmp=$(mktemp "$state/host.XXXXXXXX"); trap 'rm -f -- "$tmp"' EXIT
  aws ec2 get-console-output --instance-id "$id" --latest --query Output --output text |
    awk -v id="$id" '/^N9HOST ssh-ed25519 / {print id,$2,$3}' | sort -u >"$tmp"
  if [[ $(wc -l <"$tmp") != 1 ]] || ! ssh-keygen -lf "$tmp" >/dev/null; then
    die 'No unique n9 host key in the EC2 console yet.'
  fi
  mv "$tmp" "$known"
fi
remote() {
  local user=$1 key=dev; shift
  if [[ $user == root ]]; then key='admin'; fi
  ssh -F /dev/null -i "$config/$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=25 -o ServerAliveInterval=30 \
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$known" -o GlobalKnownHostsFile=/dev/null \
    -o "ProxyCommand=aws ec2-instance-connect open-tunnel --instance-id %h --instance-connect-endpoint-id $endpoint" \
    -l "$user" "$@"
}
case $1 in
  initialize)
    read -r -p "Type $volume to format the blank n9 disk on $id: " answer
    [[ $answer == "$volume" ]] || die 'Not confirmed.'
    ssh-keygen -lf "$config/dev.pub" >/dev/null
    read -r type key _ <"$config/dev.pub"
    [[ $type == ssh-ed25519 && $key =~ ^AAAA[A-Za-z0-9+/]{64}$ ]] || die 'Expected an Ed25519 developer public key.'
    remote root "$id" bash -s -- "$volume" "$key" <initialize.sh ;;
  profile)
    # shellcheck disable=SC2016 # The remote login shell expands $HOME and $stage.
    ./profile.sh "$config" | remote dev "$id" 'set -eu
      umask 077
      test ! -e .omp/agent || { echo "An OMP profile already exists." >&2; exit 1; }
      stage=$(mktemp -d "$HOME/.n9-profile.XXXXXXXX")
      trap "rm -rf -- \"$stage\"" EXIT
      tar -C "$stage" -xf -
      for f in config.yml models.yml omni.tux.bd.key; do test -s "$stage/agent/$f"; done
      mkdir -p .omp .agents
      mv -T "$stage/skills" .agents/skills
      mv -T "$stage/agent" .omp/agent'
    remote root "$id" systemctl start n9-omp.service ;;
  ssh) remote root -t "$id" ;;
  status) remote dev "$id" 'findmnt /srv/n9 && omp --version && chromium --version && systemctl is-active n9-volume n9-web n9-omp && zellij ls' ;;
  attach) remote dev -t "$id" 'cd /workspaces && exec zellij attach n9' ;;
  web) remote dev -N -o ExitOnForwardFailure=yes -L 127.0.0.1:8082:127.0.0.1:8082 "$id" ;;
  token) [[ -t 1 ]] || die 'Use a private terminal.'; remote dev -t "$id" zellij web --create-token ;;
esac
