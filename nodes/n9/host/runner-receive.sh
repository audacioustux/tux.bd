# shellcheck shell=bash
# Invoked by the operator's pinned root connection. A single service is the
# slot; only the one-use JIT input and the identity cross this connection.
set -euo pipefail
umask 077
unit=ci-pilot.service
d=/run/ci-input/n9
fail() { echo "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail 'Use the operator account.'
exec 9>/run/ci-pilot.lock
flock -n 9 || fail 'An admission is in progress.'
state=$(systemctl show -p ActiveState --value "$unit")
[[ $state == inactive || $state == failed ]] || fail 'The pilot slot is occupied.'
if ! mountpoint -q /srv/n9 || ! systemctl is-active --quiet n9-volume; then
  fail 'Workspace disk is not verified.'
fi
# Job data lives in a capped private tmpfs, never on the workspace volume.
[[ $(df -B1 --output=avail /srv/n9 | tail -1) -ge 25000000000 &&
   $(df -B1 --output=avail / | tail -1) -ge $((25 << 30)) &&
   $(awk '$1=="MemAvailable:" {print $2}' /proc/meminfo) -ge $((24 << 20)) ]] || fail 'Insufficient disk or memory headroom.'
[[ ! -e $d ]] || fail 'Reconcile the previous admission first.'
case ${1:-} in
  ready) echo 'One pilot slot available.'; exit ;;
  start) ;;
  *) fail 'Expected ready or start.' ;;
esac
install -d -m 700 /run/ci-input
mkdir -m 700 "$d" || fail 'An earlier admission is unresolved.'
trap 'rm -f -- "$d/job" "$d/jit"; rmdir "$d"' EXIT
IFS= read -r -t 10 -n 256 job
[[ $job =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\ [1-9][0-9]*\ [1-9][0-9]*\ [a-f0-9]{40}\ [1-9][0-9]*$ ]] || fail 'Invalid job identity.'
IFS= read -r -t 10 -n 65536 jit
[[ $jit =~ ^[a-zA-Z0-9+/]+={0,2}$ && ${#jit} -lt 65536 ]] || fail 'Invalid JIT envelope.'
# A second operator must not be able to launch the same dispatch after a
# failed job. The claim contains no credentials and lives until host loss.
read -r _ repo_id run_id _ <<< "$job"
install -d -m 700 /run/ci-claims
mkdir -m 700 "/run/ci-claims/$repo_id-$run_id" || fail 'Already attempted on this host.'
printf '%s\n' "$job" > "$d/job"
printf '%s\n' "$jit" > "$d/jit"
unset jit
# Type=exec: systemd has taken its private copies before this returns.
systemctl start "$unit"
echo "Started $unit for $job. Check the GitHub job for the outcome."
