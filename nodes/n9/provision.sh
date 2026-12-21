#!/usr/bin/env bash
# Validate the operator's inputs before initializing OpenTofu or starting a builder.
set -euo pipefail
die() { echo "$*" >&2; exit 1; }

subnet=$(aws ec2 describe-subnets --output json \
  --filters Name=default-for-az,Values=true Name=availability-zone,Values=eu-north-1c)
N9_SUBNET=$(jq -er '.Subnets | select(length == 1) | .[0].SubnetId' <<<"$subnet")
N9_VPC=$(jq -er '.Subnets[0].VpcId' <<<"$subnet")
export N9_SUBNET N9_VPC
if [[ $1 == image ]]; then exec ./image.sh; fi

config=$2
ssh-keygen -lf "$config/admin.pub" >/dev/null
vars=$config/host.tfvars.json
jq -e '
  keys - ["ami_id", "existing_endpoint", "running"] == [] and
  (.ami_id | type == "string") and (.running | type == "boolean")
' "$vars" >/dev/null || die "Check ami_id and explicit running flag in $vars"

# New endpoints are managed by OpenTofu. Borrowed ones must be ready and exclusive.
if ! jq -e '.existing_endpoint != null' "$vars" >/dev/null; then exit 0; fi
endpoint=$(jq -er .existing_endpoint.id "$vars")
sg=$(jq -er .existing_endpoint.security_group_id "$vars")
interfaces=$(aws ec2 describe-instance-connect-endpoints --instance-connect-endpoint-ids "$endpoint" --output json |
  jq -ec --arg vpc "$N9_VPC" --arg sg "$sg" '
    .InstanceConnectEndpoints[0]
    | select(.VpcId == $vpc and .State == "create-complete" and
             .PreserveClientIp == false and .SecurityGroupIds == [$sg])
    | .NetworkInterfaceIds | select(length > 0) | sort
  ') || die 'Existing endpoint is not ready or its VPC or security group differs.'

aws ec2 describe-network-interfaces --filters "Name=group-id,Values=$sg" --output json |
  jq -e --argjson expected "$interfaces" '([.NetworkInterfaces[].NetworkInterfaceId] | sort) == $expected' \
    >/dev/null || die 'Endpoint security group is shared with another interface.'

# Before the first apply there is no n9 security group. Require a known outbound path.
cidr=$(jq -er '.Subnets[0].CidrBlock' <<<"$subnet")
aws ec2 describe-security-groups --group-ids "$sg" --output json |
  jq -e --arg cidr "$cidr" '
    any(.SecurityGroups[0].IpPermissionsEgress[];
      (.IpProtocol == "-1" or (.IpProtocol == "tcp" and .FromPort <= 22 and .ToPort >= 22)) and
      any(.IpRanges[]; .CidrIp == $cidr or .CidrIp == "0.0.0.0/0"))
  ' >/dev/null || die 'Cannot confirm endpoint SSH egress to the n9 subnet.'
