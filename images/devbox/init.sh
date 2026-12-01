# shellcheck shell=sh
# Runs as the developer, from a static busybox, before anything in /nix exists.
# /nix is a volume, so that the developer can use Nix. What this image's own
# system needs is put there again at every start, from the read-only image: the
# programs that let others in must not stay as a run may have left them.
set -eu
b=/busybox
$b mkdir -p /nix/store /nix/var/nix/gcroots /nix/var/nix/db /nix/var/log
system=$($b cat /system/path)
put() { # a read-only folder cannot be renamed or emptied by its owner
  if [ -d "$1" ] && [ ! -L "$1" ]; then $b chmod -R u+w "$1"; fi
  $b rm -rf "$1"
}
put /nix/store/.new
for path in $($b cat /system/store-paths); do
  name=${path##*/}
  $b cp -a "/system/nix/store/$name" /nix/store/.new
  put "/nix/store/$name"
  if [ -d /nix/store/.new ] && [ ! -L /nix/store/.new ]; then
    $b chmod u+w /nix/store/.new
    $b mv /nix/store/.new "/nix/store/$name"
    $b chmod u-w "/nix/store/$name"
  else
    $b mv /nix/store/.new "/nix/store/$name"
  fi
done
"$system/env/bin/nix-store" --load-db < /system/registration
$b ln -sfn "$system" /nix/var/nix/gcroots/system
exec "$system/entrypoint"
