# shellcheck shell=bash
# The input paths and tools are supplied only by the Nix unit, never the job.
set -euo pipefail
: "${tools:?}" "${closure:?}" "${ca:?}"
mounts=()
while read -r path; do mounts+=(--ro-bind "$path" "$path"); done < "$closure"
proxy=http://127.0.0.1:3128
# Write no host paths. One mount namespace, a new loopback and an empty tmpfs
# per invocation. Even the Nix store is limited to this toolchain's closure.
args=(--unshare-all --unshare-user --disable-userns --new-session --die-with-parent --clearenv
  --cap-drop ALL --proc /proc --dev /dev --dir /etc --dir /run --hostname ci-pilot
  --size 6442450944 --tmpfs /work --size 536870912 --tmpfs /tmp
  --symlink "$tools/bin" /bin --symlink /bin /usr/bin
  --ro-bind "$ca" /etc/ssl/certs/ca-bundle.crt
  --ro-bind "${loader:?}" "${interpreter:?}"
  --setenv PATH /bin --setenv HOME /work --setenv RUNNER_ROOT /work/runner
  --setenv LANG C.UTF-8 --setenv TZ UTC --setenv USER runner
  --setenv SSL_CERT_FILE /etc/ssl/certs/ca-bundle.crt
  --setenv GIT_SSL_CAINFO /etc/ssl/certs/ca-bundle.crt
  --setenv NODE_EXTRA_CA_CERTS /etc/ssl/certs/ca-bundle.crt
  --setenv DOTNET_PROCESSOR_COUNT 4 --setenv DOTNET_EnableDiagnostics 0
  --setenv https_proxy "$proxy" --setenv http_proxy "$proxy"
  --setenv no_proxy 'localhost,127.0.0.1' --chdir /work)
case $1 in
  start)
    args+=(--ro-bind /run/ci-egress/proxy.sock /run/ci-proxy.sock
      --ro-bind "$CREDENTIALS_DIRECTORY/job" /etc/ci-job
      --setenv CI_JOB_POLICY "${check:?}")
    exec < "$CREDENTIALS_DIRECTORY/jit"
    command=${listen:?} ;;
  smoke) command=${smoke:?} ;;
  *) exit 64 ;;
esac
exec bwrap "${mounts[@]}" "${args[@]}" --remount-ro / -- /bin/bash "$command"
