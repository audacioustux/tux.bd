# Runs as the developer, from a static busybox, before anything in /nix exists.
# /nix is a volume, so that the developer can use Nix; this copies in whatever
# this image's system needs and the volume does not have yet (all of it the
# first time, only what changed after an update).
set -eu
b=/busybox
$b mkdir -p /nix/store /nix/var/nix/gcroots /nix/var/nix/db /nix/var/log
system=$($b cat /system/path)
if [ "$($b readlink /nix/var/nix/gcroots/system || true)" != "$system" ]; then
  for path in $($b cat /system/store-paths); do
    name=${path##*/}
    [ -e "/nix/store/$name" ] && continue
    $b rm -rf "/nix/store/.new"
    $b cp -a "/system/nix/store/$name" /nix/store/.new
    # a read-only directory cannot be renamed by its owner
    if [ -d /nix/store/.new ] && [ ! -L /nix/store/.new ]; then
      $b chmod u+w /nix/store/.new
      $b mv /nix/store/.new "/nix/store/$name"
      $b chmod u-w "/nix/store/$name"
    else
      $b mv /nix/store/.new "/nix/store/$name"
    fi
  done
  "$system/env/bin/nix-store" --load-db < /system/registration
  # last, so an interrupted copy starts again
  $b ln -sfn "$system" /nix/var/nix/gcroots/system
fi
exec "$system/entrypoint"
