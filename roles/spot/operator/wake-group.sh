#!/bin/sh
# Starts @name@, a spot unit that is its group's machine (tux.bd roles/spot,
# group.tf), when runs wait and no worker has room: `remote` runs it. Written
# by spot.sh place. The key in wake.env may set the units' groups' size and read
# how that went, nothing else. AWS tries each type the group allows; a launch
# it could not make shows as a failed activity, and ends this non-zero, so that
# `remote` stops waiting for the unit. The group keeps trying: a machine that
# comes later takes what then waits, or rests after 17 idle minutes.
set -a
# shellcheck source=/dev/null
. "${0%/*}/../wake.env"
asg() { aws autoscaling "$@" --region @region@ --output text; }
before=$(asg describe-scaling-activities --auto-scaling-group-name @target@ --max-items 1 --query 'Activities[0].ActivityId')
tries=0
while [ "$tries" -lt 30 ]; do
  # Again each time: a machine ending as this began lowers the size after it.
  asg set-desired-capacity --auto-scaling-group-name @target@ --desired-capacity 1 || exit
  n=$(asg describe-auto-scaling-groups --auto-scaling-group-names @target@ \
    --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService' || starts_with(LifecycleState, 'Pending')])") || n=
  case $n in [1-9]*) exit 0 ;; esac
  # shellcheck disable=SC2046 # two words: its id and how it went
  set -- $(asg describe-scaling-activities --auto-scaling-group-name @target@ --max-items 1 --query 'Activities[0].[ActivityId,StatusCode]')
  if [ "${1:-}" != "$before" ] && [ "${2:-}" = Failed ]; then
    asg describe-scaling-activities --auto-scaling-group-name @target@ --max-items 1 --query 'Activities[0].StatusMessage' >&2
    exit 1
  fi
  tries=$((tries + 1))
  sleep 10
done
# Still trying after five minutes: `remote` waits for it as for any start.
