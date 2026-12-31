#!/usr/bin/env bash
# Sent over verified root SSH. Applies a reviewed commit to the running host.
# "preview" fetches its finished system (pack-system.sh) and prints what would
# change; "switch" activates the previewed system; "rollback" returns to the one
# that ran before it. Nothing is ever compiled here. The boot loader is never
# touched: a reboot starts the image's own system again.
set -euo pipefail
action=$1
next=/run/n9-deploy/system
previous=/nix/var/nix/gcroots/n9-previous

as_dev() { # [NAME=VALUE]... COMMAND...
  setpriv --reuid=1100 --regid=1100 --init-groups \
    env -i PATH=/run/current-system/sw/bin XDG_RUNTIME_DIR=/run/user/1100 "$@"
}

# What a switch would do to dev's own services, which its dry run leaves out.
# NixOS's planner does tell when called the way the switch itself calls it.
user_plan() {
  local planner
  planner=$(readlink -f "$1/bin/.switch-to-configuration-wrapped") || return 1
  # An older one knows no dry run here, and would act.
  grep -qF 'would NOT restart' "$planner" || return 1
  as_dev __NIXOS_SWITCH_TO_CONFIGURATION_PARENT_EXE="$planner" NIXOS_ACTION=dry-activate \
    OLD_TOPLEVEL="$(readlink -f /run/current-system)" TOPLEVEL="$1" timeout 60 "$planner" 2>&1
}

# The units a plan on stdin stops or restarts, and all that go down with them.
# The arguments are the systemctl of their manager.
ending() {
  local all='' more
  more=$(sed -nE 's/^would (stop|restart) the following (user )?units: //p' | sed 's/, /\n/g' | sort -u)
  while [[ $more != "$all" ]]; do
    all=$more
    mapfile -t units <<<"$all"
    more=$("$@" show -P RequiredBy -P RequisiteOf -P BoundBy -P ConsistsOf -P PropagatesStopTo -- "${units[@]}") || return 1
    more=$(tr -s ' ' '\n' <<<"$all"$'\n'"$more" | sed '/^$/d' | sort -u)
  done
  echo "$all"
}

# Stopping one of these ends agent work, or SSH and the workspace with it.
# Orca runs in dev's user manager, and ends with that too.
guard() {
  local plan users='' ends linger
  local kept='n9-volume|n9-omp|n9-project-[a-z]+|nftables|user@1100|user-runtime-dir@1100|orca-n9'
  "$1/bin/switch-to-configuration" check || return 1
  plan=$("$1/bin/switch-to-configuration" dry-activate 2>&1) || { echo "$plan" >&2; return 1; }
  echo "$plan"
  if systemctl is-active --quiet user@1100.service; then
    users=$(user_plan "$1") || {
      echo "$users" >&2
      echo "Refused: cannot tell what this would do to dev's user services." >&2
      return 1
    }
    [[ -z $users ]] || echo "$users"
  fi
  # A session first opened in the browser runs inside the web server's unit.
  if (($(cat /sys/fs/cgroup/system.slice/n9-web.service/cgroup.procs 2>/dev/null | wc -l) > 1)); then
    kept+='|n9-web'
  fi
  ends=$(ending systemctl <<<"$plan") || return 1
  users=$(ending as_dev systemctl --user <<<"$users") || return 1
  ends=$(grep -xE "($kept)\.service|srv-n9\.mount" <<<"$ends"$'\n'"$users" | sort -u | paste -sd ' ') || true
  if [[ -n $ends ]]; then
    echo "Refused: this would stop agent sessions, the workspace or the firewall: $ends" >&2
    return 1
  fi
  # This would end it later: with dev's last login.
  linger=$(sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' "$1/etc/systemd/system/linger-users.service" 2>/dev/null) || true
  if [[ -n $linger ]] && grep -Eq '^declare -a nonLingeringUserNames=\((.* )?dev( .*)?\)' "$linger"; then
    echo "Refused: dev would no longer linger, and Orca would end with dev's last login." >&2
    return 1
  fi
}

orca() { as_dev systemctl --user show -P MainPID orca-n9.service 2>/dev/null || true; }

# A named unit outlives a dropped connection and excludes a second deploy. Its
# output goes to the journal: writing to a closed SSH pipe would abort it. It
# holds the CI runner's slot (runner-receive.sh) until the switch is over, so
# that no job is cut off by it and none starts meanwhile.
activate() {
  local status=0 since unit before after
  before=$(orca)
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
  if [[ ${before:-0} != 0 ]]; then
    after=$(orca)
    case ${after:-0} in
      "$before") echo 'orca-n9: still running' ;;
      0) echo 'orca-n9: was stopped' >&2; status=1 ;;
      *) echo 'orca-n9: was restarted' >&2; status=1 ;;
    esac
  fi
  return "$status"
}

# preview SYSTEM SHA256 URL: SYSTEM is the store path the operator expects of
# the reviewed commit, SHA256 what GitHub recorded of its build at URL.
fetch() {
  local system=$1 digest=$2 url=$3 name='/nix/store/[a-z0-9]{32}-[A-Za-z0-9+._?=-]+' missing
  [[ $system =~ ^$name$ && $digest =~ ^[0-9a-f]{64}$ ]] || { echo 'Refused: not a store path and a SHA-256.' >&2; return 1; }
  work=$(mktemp -d -p /var/tmp)
  trap 'rm -rf -- "$work"' EXIT
  curl --fail --silent --show-error --location --max-time 1800 --output "$work/system.zip" "$url"
  sha256sum --check --status <<<"$digest  $work/system.zip" || {
    echo 'Refused: these are not the bytes that GitHub recorded for this build.' >&2
    return 1
  }
  unzip -q "$work/system.zip" own public own.nar.zst -d "$work"
  rm -- "$work/system.zip"
  if grep -qvxE "$name" "$work/own" "$work/public"; then
    echo 'Refused: the build lists something other than store paths.' >&2
    return 1
  fi
  mapfile -t public <"$work/public"
  mapfile -t own <"$work/own"
  # From the public cache, by its signature. Asked for outputs, Nix has nothing
  # to compile them from.
  nix-store --realise --keep-going --option max-jobs 0 "${public[@]}" >/dev/null 2>"$work/log" || true
  zstd -dcq "$work/own.nar.zst" | nix-store --import >/dev/null 2>>"$work/log" || true
  missing=$(nix-store --check-validity --print-invalid "$system" "${own[@]}" "${public[@]}" | sort -u)
  if [[ -n $missing ]]; then
    tail -n 5 "$work/log" >&2
    printf 'Refused: n9 compiles nothing, and these are missing:\n%s\n' "$missing" >&2
    return 1
  fi
  nix-store --realise --add-root "$next" "$system" >/dev/null
}

case $action in
  preview)
    rm -f -- "$next" # so that a refusal leaves nothing to switch to
    free=$(df --output=avail --block-size=1M /nix | tail -n 1)
    ((free >= 10240)) || { echo "Only ${free// /} MiB free on the system disk; 10240 needed." >&2; exit 1; }
    mkdir -p "${next%/*}"
    fetch "$2" "$3" "$4"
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
  *) echo 'Usage: deploy.sh preview SYSTEM SHA256 URL | switch SYSTEM | rollback' >&2; exit 2 ;;
esac
