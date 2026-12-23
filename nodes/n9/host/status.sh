# shellcheck shell=bash
# Never forward pane text, prompts, filenames or raw service output to viewers.
set -eu
cd /run/n9-status
state() {
  if systemctl is-active --quiet "$1"; then echo active; else echo inactive; fi
}
{
  echo 'Tickify | read-only service status'
  date -u '+Updated: %Y-%m-%d %H:%M:%S UTC'
  echo 'If older than two minutes, status is stale.'
  echo
  printf 'Workspace disk:      %s\n' "$(state n9-volume.service)"
  printf 'Managed coordinator: %s\n' "$(state n9-project-tickify.service)"
  echo
  echo 'Service state does not indicate release readiness.'
  echo 'Questions and requests: GitHub issue #255'
} > tickify.tmp
chmod 0644 tickify.tmp
mv -f tickify.tmp tickify.txt
