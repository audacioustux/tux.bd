#!/usr/bin/env bash
# Run from the operator account, not from an agent or runner.
set -euo pipefail
umask 077
cd "$(dirname "$0")"

case ${1:-} in
  check)
    TF_DATA_DIR=$(mktemp -d); export TF_DATA_DIR
    trap 'rm -rf -- "$TF_DATA_DIR"' EXIT
    tofu init -backend=false -input=false -lockfile=readonly >/dev/null
    tofu fmt -check -diff
    tofu validate
    tofu test
    TF_DATA_DIR="$TF_DATA_DIR/console" tofu -chdir=console init -backend=false -input=false -lockfile=readonly >/dev/null
    tofu -chdir=console fmt -check -diff
    TF_DATA_DIR="$TF_DATA_DIR/console" tofu -chdir=console validate
    shellcheck ./*.sh host/*.sh profile/*.sh
    python3 -B -m unittest discover -s ../../roles/ci-runner
    nix eval --raw "path:$PWD#nixosConfigurations.n9.config.system.build.toplevel.drvPath" --no-write-lock-file
    echo
    exit ;;
  runner-ready|runner-start) [[ ! -t 0 ]] || { echo 'Use roles/ci-runner/issue.py.' >&2; exit 2; } ;;
  image|plan|apply|initialize|profile|deploy|rollback|ssh|attach|tickify|anydrop|cortex|thegrid|web|token|viewer-token|status) ;;
  *) echo 'Usage: n9.sh check|image|plan|apply|initialize|profile|deploy|rollback|ssh|attach|tickify|anydrop|cortex|thegrid|web|token|viewer-token|status' >&2; exit 2 ;;
esac

config=${XDG_CONFIG_HOME:-$HOME/.config}/tux.bd/n9
state=${XDG_STATE_HOME:-$HOME/.local/state}/tux.bd/n9
mkdir -p "$state"; chmod 700 "$state"
export AWS_REGION=eu-north-1 AWS_DEFAULT_REGION=eu-north-1 AWS_PAGER='' AWS_PROFILE=${AWS_PROFILE:-tickify}
account=$(<"$config/account")
if [[ ! $account =~ ^[0-9]{12}$ || $(aws sts get-caller-identity --query Account --output text) != "$account" ]]; then
  echo 'Wrong AWS account.' >&2
  exit 1
fi

# Keep the provider, state and backups outside the checkout.
export TF_DATA_DIR="$state/providers" TF_VAR_account_id="$account"
init() {
  tofu init -lockfile=readonly -input=false -backend-config="path=$state/terraform.tfstate" >/dev/null
}

case $1 in
  image) exec ./provision.sh image ;;
  plan|apply)
    ./provision.sh "$1" "$config"
    TF_VAR_admin_key=$(<"$config/admin.pub"); export TF_VAR_admin_key
    init
    exec tofu "$1" -var-file="$config/host.tfvars.json" ;;
  *)
    init
    exec ./access.sh "$1" "$config" "$state" ;;
esac
