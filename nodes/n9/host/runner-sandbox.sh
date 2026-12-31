# shellcheck shell=bash
# The input paths and tools are supplied only by the Nix unit, never the job.
set -euo pipefail
: "${tools:?}" "${closure:?}" "${ca:?}" "${filter:?}"

# Runs beside the sandbox, out of the job's reach. Descriptor 3 is ci-receive's
# pipe: it brings the registration and then "seen", once GitHub has given this
# runner its job. A pipe that closes before is a receiver that died. The times
# are for one that hangs; its own are shorter.
admission() {
  local line
  exec 4>&-
  # Without its newline a line was cut short, and read fails.
  if IFS= read -r -t 110 -u 3 line; then printf '%s\n' "$line"; fi
  exec >/dev/null
  if IFS= read -r -t 90 -u 3 line && [[ $line == seen ]]; then return; fi
  # $$ is still the unit's main process, by then bubblewrap.
  timeout 20 "${stop:?}" $$ || kill -KILL $$
}

mounts=()
while read -r path; do mounts+=(--ro-bind "$path" "$path"); done < "$closure"
proxy=http://127.0.0.1:3128
# Write no host paths. One mount namespace, a new loopback and an empty tmpfs
# per invocation. Even the Nix store is limited to this toolchain's closure.
args=(--unshare-all --unshare-user --disable-userns --new-session --die-with-parent --clearenv
  --cap-drop ALL --seccomp 9 --proc /proc --dev /dev --dir /etc --dir /run --hostname ci-pilot
  --size "${work_size:?}" --tmpfs /work --size "${tmp_size:?}" --tmpfs /tmp
  --perms 1777 --size "${shm_size:?}" --tmpfs /dev/shm --remount-ro /dev
  --symlink "$tools/bin" /bin --symlink /bin /usr/bin
  --ro-bind "$ca" /etc/ssl/certs/ca-bundle.crt
  --ro-bind "${loader:?}" "${interpreter:?}"
  --setenv PATH /bin --setenv HOME /work --setenv RUNNER_ROOT /work/runner
  --setenv LANG C.UTF-8 --setenv TZ UTC --setenv USER runner
  --setenv SSL_CERT_FILE /etc/ssl/certs/ca-bundle.crt
  --setenv GIT_SSL_CAINFO /etc/ssl/certs/ca-bundle.crt
  --setenv NODE_EXTRA_CA_CERTS /etc/ssl/certs/ca-bundle.crt
  --setenv DOTNET_PROCESSOR_COUNT 4 --setenv DOTNET_EnableDiagnostics 0
  # When memory runs out, a step goes before the listener that reports it.
  --setenv PIPELINE_JOB_OOMSCOREADJ 1000
  --setenv https_proxy "$proxy" --setenv http_proxy "$proxy"
  --setenv no_proxy 'localhost,127.0.0.1' --chdir /work)
case $1 in
  start)
    args+=(--ro-bind /run/ci-egress/proxy.sock /run/ci-proxy.sock
      --ro-bind "$CREDENTIALS_DIRECTORY/job" /etc/ci-job
      --setenv CI_JOB_POLICY "${check:?}")
    command=${listen:?}
    # Descriptor 4 hears why bubblewrap fails, or what runner-listen.sh finds.
    exec 3< <(admission) 2>&4 ;;
  smoke) command=${smoke:?} ;;
  *) exit 64 ;;
esac
exec bwrap "${mounts[@]}" "${args[@]}" --remount-ro / -- /bin/bash "$command" 9< "$filter"
