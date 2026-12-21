# shellcheck shell=sh
# The main process is an ssh agent, in memory only: the passphrase is asked
# once, then every eight hours.
/busybox chmod 700 "$HOME"
exec /bin/ssh-agent -D -a /run/agent -t 8h
