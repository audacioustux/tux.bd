#!/usr/bin/env bash
# n9.sh selects the account and initializes the backend before connecting.
set -euo pipefail
die() { echo "$*" >&2; exit 1; }
[[ $# == 3 && ${TF_DATA_DIR:-} == "$3/providers" && -n ${TF_VAR_account_id:-} ]] || die 'Run through n9.sh to select the account and state.'
config=$2
state=$3

connection=$(tofu output -json connection)
endpoint=$(jq -er .endpoint <<<"$connection")
volume=$(jq -er .volume <<<"$connection")
[[ $endpoint =~ ^eice-[0-9a-f]{17}$ && $volume =~ ^vol-[0-9a-f]{17}$ && $(jq -r .group <<<"$connection") == n9 ]] || die 'Unexpected n9 state.'
id=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names n9 --output json |
  jq -er '[.AutoScalingGroups[].Instances[] | select(.LifecycleState=="InService")] | select(length==1) | .[0].InstanceId') || die 'No single in-service n9 instance.'
[[ $id =~ ^i-[0-9a-f]{17}$ ]] || die 'Invalid instance ID.'

# Pin the replacement's key from the authenticated EC2 console, never from SSH.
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
  ssh -F /dev/null -i "$config/$key" -o IdentitiesOnly=yes -o BatchMode=yes \
    -o ConnectTimeout=25 -o ServerAliveInterval=30 -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$known" -o GlobalKnownHostsFile=/dev/null \
    -o "ProxyCommand=aws ec2-instance-connect open-tunnel --instance-id %h --instance-connect-endpoint-id $endpoint" \
    -l "$user" "$@"
}

case $1 in
  runner) remote root "$id" ci-receive ;;
  initialize)
    read -r -p "Type $volume to format the blank n9 disk on $id: " answer
    [[ $answer == "$volume" ]] || die 'Not confirmed.'
    ssh-keygen -lf "$config/dev.pub" >/dev/null
    read -r type key _ <"$config/dev.pub"
    [[ $type == ssh-ed25519 && $key =~ ^AAAA[A-Za-z0-9+/]{64}$ ]] || die 'Expected an Ed25519 developer public key.'
    remote root "$id" bash -s -- "$volume" "$key" <initialize.sh ;;
  profile)
    # The archive occupies stdin; send the installer as the remote command.
    installer=$(<profile/install.sh)
    ./profile/pack.sh "$config" | remote dev "$id" "$installer"
    remote root "$id" systemctl start n9-omp.service ;;
  deploy)
    rev=$(git rev-parse --verify 'HEAD^{commit}')
    git ls-remote --exit-code https://github.com/audacioustux/tux.bd.git refs/heads/main | grep -q "^$rev" || die 'Check out the current upstream main first.'
    git diff --quiet HEAD -- . || die 'Commit the reviewed n9 changes first.'
    # The name of a system follows from its sources, so evaluating the reviewed
    # ones here tells their build from any other commit's.
    system=$(nix --extra-experimental-features 'nix-command flakes' eval --raw \
      '.#nixosConfigurations.n9.config.system.build.toplevel' --no-write-lock-file)
    # GitHub's address is good for a minute, and n9 fetches from it directly:
    # the SSH tunnel throttles large transfers.
    build=$(./find-system.sh "$rev")
    remote root "$id" bash -s -- preview "$system" "${build%% *}" "$(printf %q "${build#* }")" <deploy.sh
    read -r -p "Type ${rev:0:12} to apply this to the running n9: " answer
    [[ $answer == "${rev:0:12}" ]] || die 'Not confirmed. Nothing was changed.'
    remote root "$id" bash -s -- switch "$system" <deploy.sh ;;
  rollback)
    read -r -p 'Type rollback to return n9 to its previous system: ' answer
    [[ $answer == rollback ]] || die 'Not confirmed. Nothing was changed.'
    remote root "$id" bash -s -- rollback <deploy.sh ;;
  ssh) remote root -t "$id" ;;
  status) remote dev "$id" 'findmnt /srv/n9 && omp --version && chromium --version && systemctl is-active n9-volume n9-web n9-omp && zellij ls' ;;
  attach) remote dev -t "$id" 'cd /workspaces && exec zellij attach n9' ;;
  tickify|anydrop|cortex|thegrid) remote dev -t "$id" "zellij ls --short | grep -qxF $1 && exec zellij attach $1" ;;
  viewer-token)
    [[ -t 1 ]] || die 'Use a private terminal.'
    remote root "$id" 'systemctl is-active --quiet n9-viewer-web && exec runuser -u n9-viewer -- env HOME=/srv/n9/viewer XDG_DATA_HOME=/srv/n9/viewer/.local/share zellij web --create-read-only-token' ;;
  web) remote dev -N -o ExitOnForwardFailure=yes -L 127.0.0.1:8082:127.0.0.1:8082 "$id" ;;
  token) [[ -t 1 ]] || die 'Use a private terminal.'; remote dev -t "$id" zellij web --create-token ;;
esac
