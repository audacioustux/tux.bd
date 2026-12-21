#!/usr/bin/env bash
# Run by n9.sh after it checks the AWS account. No SSH key, instance role or data disk.
set -euo pipefail
rev=$(git rev-parse --verify 'HEAD^{commit}')
name=tux-n9-$rev
# Snapshot publication can outlast the AWS CLI's ten-minute waiter. Rerunning
# the task continues waiting for the same image, never starts a second builder.
wait_for_image() {
  local state
  echo "$name: $1 (waiting for availability)"
  for _ in {1..120}; do
    state=$(aws ec2 describe-images --owners self --image-ids "$1" --query 'Images[0].State' --output text)
    case $state in
      available) echo "$1 available"; return ;;
      pending) sleep 30 ;;
      *) echo "$1: $state" >&2; return 1 ;;
    esac
  done
  echo "$1 still pending; rerun task n9:image to check again." >&2
  return 1
}
existing=$(aws ec2 describe-images --owners self --filters "Name=name,Values=$name" --query 'Images[0].ImageId' --output text)
if [[ $existing != None && -n $existing ]]; then
  wait_for_image "$existing"
  exit 0
fi
[[ -t 0 ]] || { echo 'Run task n9:image in a terminal.' >&2; exit 2; }
printf 'Build %s from GitHub using a paid m7g.large in eu-north-1c? Type %s: ' "$name" "${rev:0:12}"
read -r answer
[[ $answer == "${rev:0:12}" ]] || exit 1
# The public repository must already contain the exact revision the owner reviewed.
git ls-remote --exit-code https://github.com/audacioustux/tux.bd.git refs/heads/main | grep -q "^$rev" || { echo 'Check out the current upstream main first.' >&2; exit 1; }
git diff --quiet HEAD -- . || { echo 'Commit the reviewed n9 changes first.' >&2; exit 1; }
stock=$(aws ec2 describe-images --owners 427812963091 --filters 'Name=name,Values=nixos/26.05*' \
  Name=architecture,Values=arm64 Name=boot-mode,Values=uefi Name=state,Values=available \
  Name=root-device-name,Values=/dev/xvda --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
[[ $stock =~ ^ami-[0-9a-f]{17}$ ]] || { echo 'No matching NixOS AMI.' >&2; exit 1; }
work=$(mktemp -d)
builder=''
group=''
cleanup() {
  rm -rf -- "$work"
  if [[ -n $builder ]]; then
    aws ec2 terminate-instances --instance-ids "$builder" >/dev/null
    aws ec2 wait instance-terminated --instance-ids "$builder"
  fi
  if [[ -n $group ]]; then aws ec2 delete-security-group --group-id "$group" >/dev/null; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
sed "s/@revision@/$rev/g" image-data.sh >"$work/user-data"
group=$(aws ec2 create-security-group --group-name "$name" --description 'No inbound access to n9 image builder' --vpc-id "$N9_VPC" --query GroupId --output text)
echo "Builder group: $group"
builder=$(aws ec2 run-instances --image-id "$stock" --instance-type m7g.large --subnet-id "$N9_SUBNET" \
  --associate-public-ip-address --security-group-ids "$group" --instance-initiated-shutdown-behavior stop \
  --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=32,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}' \
  --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1 --user-data "file://$work/user-data" \
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$name}]" --query 'Instances[0].InstanceId' --output text)
echo "Builder: $builder ($stock)"
# The stock waiter's ten minutes is too short for a cold rebuild.
for _ in {1..150}; do
  state=$(aws ec2 describe-instances --instance-ids "$builder" --query 'Reservations[0].Instances[0].State.Name' --output text)
  [[ $state == stopped ]] && break
  [[ $state == pending || $state == running || $state == stopping ]] || break
  sleep 30
done
[[ $state == stopped ]] || { echo "Builder did not stop cleanly ($state)." >&2; exit 1; }
# EC2 can take over five minutes to publish a stopped instance's console.
for _ in {1..60}; do
  aws ec2 get-console-output --instance-id "$builder" --query Output --output text >"$work/console"
  grep -aFq 'n9-image:' "$work/console" && break
  sleep 20
done
grep -aFq "n9-image: built $rev" "$work/console" || { grep -a 'n9-image:' "$work/console" >&2 || true; exit 1; }
ami=$(aws ec2 create-image --instance-id "$builder" --name "$name" --tag-specifications \
  "ResourceType=image,Tags=[{Key=tux.bd,Value=nodes/n9},{Key=revision,Value=$rev}]" \
  "ResourceType=snapshot,Tags=[{Key=tux.bd,Value=nodes/n9},{Key=Name,Value=$name}]" --query ImageId --output text)
wait_for_image "$ami"
