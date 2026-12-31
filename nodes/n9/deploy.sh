#!/usr/bin/env bash
# Sent over verified root SSH. Applies a reviewed commit to the running host.
# "preview" builds it and prints what would change; "switch" activates the
# previewed system; "rollback" returns to the one that ran before it. The boot
# loader is never touched: a reboot starts the image's own system again.
set -euo pipefail
action=$1
next=/run/n9-deploy/system
previous=/nix/var/nix/gcroots/n9-previous

# Stopping one of these ends agent work, or SSH and the workspace with it.
guard() {
  local plan kept='n9-volume|n9-omp|n9-project-[a-z]+|nftables'
  "$1/bin/switch-to-configuration" check || return 1
  plan=$("$1/bin/switch-to-configuration" dry-activate 2>&1) || { echo "$plan" >&2; return 1; }
  echo "$plan"
  # A session first opened in the browser runs inside the web server's unit.
  if (($(cat /sys/fs/cgroup/system.slice/n9-web.service/cgroup.procs 2>/dev/null | wc -l) > 1)); then
    kept+='|n9-web'
  fi
  if grep -Eq "^would (stop|restart) the following units: (.*, )?(($kept)\.service|srv-n9\.mount)(,|\$)" <<<"$plan"; then
    echo 'Refused: this would stop agent sessions, the workspace or the firewall.' >&2
    return 1
  fi
}

# A named unit outlives a dropped connection and excludes a second deploy. Its
# output goes to the journal: writing to a closed SSH pipe would abort it. It
# holds the CI runner's slot (runner-receive.sh) until the switch is over, so
# that no job is cut off by it and none starts meanwhile.
activate() {
  local status=0 since unit
  since=$(date '+%F %T')
  # shellcheck disable=SC2016 # for the unit's own shell
  systemd-run --unit=n9-deploy --collect --wait --quiet --expand-environment=no \
    "$(command -v flock)" --nonblock --close --conflict-exit-code 75 /run/ci-pilot.lock \
    "$BASH" -c 'for unit in ci-pilot ci-pilot-smoke; do
        state=$("$2" show -p ActiveState --value "$unit.service")
        [[ $state == inactive || $state == failed ]] || exit 75
      done
      exec "$1/bin/switch-to-configuration" test' - "$1" "$(command -v systemctl)" || status=$?
  if ((status == 75)); then
    echo 'Refused: the CI runner has a job. Nothing was changed. Try again after it, or run: systemctl stop ci-pilot' >&2
    return "$status"
  fi
  journalctl --unit=n9-deploy --since="$since" --output=cat --no-pager
  echo "Now running $(readlink -f /run/current-system)"
  mountpoint /srv/n9 || status=1
  for unit in n9-volume n9-web n9-omp nftables sshd; do
    printf '%s: ' "$unit"
    systemctl is-active "$unit" || status=1
  done
  return "$status"
}

case $action in
  preview)
    rev=$2
    [[ $rev =~ ^[0-9a-f]{40}$ ]]
    free=$(df --output=avail --block-size=1M /nix | tail -n 1)
    ((free >= 10240)) || { echo "Only ${free// /} MiB free on the system disk; 10240 needed." >&2; exit 1; }
    mkdir -p "${next%/*}"
    nix build --out-link "$next" \
      "github:audacioustux/tux.bd/$rev?dir=nodes/n9#nixosConfigurations.n9.config.system.build.toplevel"
    guard "$(readlink -f "$next")"
    for part in kernel initrd; do
      [[ $(readlink -f "$next/$part") == "$(readlink -f "/run/booted-system/$part")" ]] ||
        echo "The new $part waits for the next image."
    done ;;
  switch)
    system=$(readlink -f "$next")
    [[ $system == "$2" ]] || { echo 'The preview changed. Run it again.' >&2; exit 1; }
    guard "$system" >/dev/null
    current=$(readlink -f /run/current-system)
    earlier=$(readlink "$previous" || true)
    [[ $current == "$system" ]] || ln -sfn "$current" "$previous"
    activate "$system" || {
      status=$?
      # Failed before activation: keep the way back that was there.
      [[ -z $earlier || $(readlink -f /run/current-system) != "$current" ]] || ln -sfn "$earlier" "$previous"
      exit "$status"
    } ;;
  rollback)
    [[ -e $previous ]] || { echo 'No earlier system to return to.' >&2; exit 1; }
    system=$(readlink -f "$previous")
    [[ $system != "$(readlink -f /run/current-system)" ]] || { echo 'Already on the earlier system.' >&2; exit 1; }
    guard "$system"
    activate "$system" ;;
  *) echo 'Usage: deploy.sh preview REVISION | switch SYSTEM | rollback' >&2; exit 2 ;;
esac
