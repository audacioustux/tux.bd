# shellcheck shell=bash
# Runs in the very same sandbox as the listener, with no registration.
set -euo pipefail
[[ $(id -u) != 0 && $HOME == /work && -w /work && ! -e /work/previous ]]
[[ ! -v ACTIONS_RUNNER_INPUT_JITCONFIG && ! -v AWS_PROFILE && ! -v SSH_AUTH_SOCK ]]
[[ ! -e /srv/n9 && ! -e /workspaces && ! -e /run/docker.sock && ! -e /nix/var/nix/daemon-socket ]]
[[ ! -e /run/credentials && ! -e /home/dev && ! -e /root && ! -e /run/ci-input ]]
[[ ! -e /sys/class/net && ! -w /bin && ! -w /etc && ! -w /nix/store ]]
awk '/^CapEff:/ {empty=($2=="0000000000000000")} /^NoNewPrivs:/ {nn=$2} END{exit !empty || !nn}' /proc/self/status
# No non-loopback routes or interfaces, not simply a failed request.
awk 'NR > 2 && $1 != "lo:" {bad=1} $1=="lo:"{lo=1} END{exit bad || !lo}' /proc/net/dev
[[ $(wc -l < /proc/net/route) == 1 ]]
[[ $(bun --version) == 1.4.4 ]]
# The suite launcher re-execs process.execPath with a clean environment.
bun --no-install -e 'const p = Bun.spawnSync([process.execPath, "--version"], {env:{}}); if (p.exitCode || p.stdout.toString().trim() !== Bun.version) process.exit(1)'
git init --quiet /work/previous
printf 'Runner isolation passed: %s, Bun %s, %s\n' "$(uname -m)" "$(bun --version)" "$(git --version)"
