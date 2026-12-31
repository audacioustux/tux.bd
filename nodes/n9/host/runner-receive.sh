# shellcheck shell=bash
# n9's half of roles/ci-runner/issue.py, over the operator's root connection.
# This process holds the one slot from the first check until GitHub has given
# the runner its job. Lines in, and the answer to each:
#   OWNER/REPO REPO_ID RUN_ID SHA CHECK_RUN_ID   ready, once a runner is proven
#   claim                                        claimed
#   the encoded_jit_config GitHub issued         delivered
#   seen                                         alone: the job goes on by itself
# Ending before that, killed included, ends the runner.
set -euo pipefail
umask 077
trap '' PIPE # the operator may be gone; there is still a runner to stop
unit=ci-pilot.service
d=/run/ci-input/n9
fail() { echo "n9: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail 'Use the operator account.'

exec 9>/run/ci-pilot.lock
flock -n 9 || fail 'Another admission or a deploy holds the slot.'
# A child that outlived this process would hold the lock and the pipe.
run() { "$@" 5<&- 6<&- 7>&- 8>&- 9>&-; }
for other in "$unit" ci-pilot-smoke.service; do
  state=$(run systemctl show -p ActiveState --value "$other")
  [[ $state == inactive || $state == failed ]] || fail "The slot is occupied: $other is $state."
done
if ! mountpoint -q /srv/n9 || ! run systemctl is-active --quiet n9-volume; then
  fail 'The workspace disk is not verified.'
fi
# The job writes only to memory. These are what the projects here need left.
(( $(df -B1 --output=avail /srv/n9 | tail -1) >= 40000000000 )) ||
  fail 'Less than 40 GB of the workspace disk is free.'
(( $(runner-memory) >= 12 << 20 )) ||
  fail 'Too little memory is available: the job may take 12 GiB, and n9 must keep its reserve.'
# 16 CPUs, of which the job may take four.
read -r one five _ < /proc/loadavg
(( ${one%.*} < 12 && ${five%.*} < 12 )) || fail "Too busy: the load is $one, and $five over five minutes."

IFS= read -r -t 10 -n 256 job || fail 'No job identity came.'
[[ $job =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\ [1-9][0-9]*\ [1-9][0-9]*\ [a-f0-9]{40}\ [1-9][0-9]*$ ]] || fail 'Invalid job identity.'
# Beside the operator's own claim, for a second operator. Until n9 is replaced.
read -r _ repo_id run_id _ <<< "$job"
claim=/run/ci-claims/$repo_id-$run_id
[[ ! -e $claim ]] || fail 'Already attempted on this host.'

started=
finish() {
  rm -rf -- "$d"
  [[ -z $started ]] || run systemctl stop "$unit"
}
trap finish EXIT
rm -rf -- "$d" # of a receiver that was killed; nothing runs, so nothing needs it
mkdir -p "$d"
printf '%s\n' "$job" > "$d/job"
mkfifo "$d/registration" "$d/ready"
# Both ends, or opening would wait for the unit; then only the end needed here.
exec 8<> "$d/registration" 6<> "$d/ready"
started=yes
run systemctl start "$unit" || fail 'The runner does not start: journalctl -u ci-pilot.'
exec 7> "$d/registration" 5< "$d/ready" 8>&- 6>&-
rm -rf -- "$d"
status=0
IFS= read -r -t 30 -u 5 said || status=$?
(( status <= 128 )) || fail 'The runner cannot work: it proved nothing in 30 seconds.'
[[ $said == ready ]] || fail "The runner cannot work: ${said:-it ended.}"
exec 5<&-

# issue.py knows of this minute.
deadline=$((SECONDS + 60))
echo ready
{ IFS= read -r -t 60 -n 16 word && [[ $word == claim ]]; } || fail 'Nothing was claimed.'
mkdir -p /run/ci-claims
mkdir "$claim" 2>/dev/null || fail 'Already attempted on this host.'
echo claimed
(( deadline > SECONDS )) || fail 'No registration came in time.'
IFS= read -r -t $((deadline - SECONDS)) -n 65536 registration || fail 'No whole registration came in time.'
[[ $registration =~ ^[a-zA-Z0-9+/]+={0,2}$ && ${#registration} -lt 65536 ]] || fail 'Invalid registration.'
printf '%s\n' "$registration" >&7 || fail 'The runner has ended.'
unset registration
echo delivered
{ IFS= read -r -t 75 -n 16 word && [[ $word == seen ]]; } ||
  fail 'GitHub was not seen to give this runner its job. Stopping it.'
{ echo seen >&7; } 2>/dev/null || true # it may have finished by now
started=
echo alone || true # whether or not the operator still hears it
