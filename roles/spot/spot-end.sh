# shellcheck shell=bash
# Ends this machine and lowers its group's size, so that the group starts no other
# (group.nix): a machine that powers off is replaced, forever if its cause stays.
# The machine's role may do this to its own group's machines only.
imds=http://169.254.169.254/latest
token=$(curl --fail --silent --show-error --request PUT --header 'X-aws-ec2-metadata-token-ttl-seconds: 60' "$imds/api/token")
get() { curl --fail --silent --show-error --header "X-aws-ec2-metadata-token: $token" "$imds/$1"; }
AWS_REGION=$(get meta-data/placement/region)
export AWS_REGION
aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$(get meta-data/instance-id)" \
  --should-decrement-desired-capacity --output text
