#!/bin/sh
# A Docker engine for a node on a Mac where nobody types an admin password and
# nobody sees the screen: Colima's Linux VM and the Docker CLI, pinned and
# checked, all in ~/.guest. None of the Mac's folders is shared into the VM. A
# login agent keeps the engine running, and the Mac awake while it runs.
#
# On the Mac, in the node's folder (its guest.conf has VM_CPUS, VM_MEMORY and
# VM_DISK, in GiB):   sh ../../roles/guest/engine.sh
# Again after changing them: the VM restarts, and runs in it are lost.
# Then, in every shell:   . ~/.guest/env
# Remove:  launchctl bootout gui/$(id -u)/tux.guest.engine
#          rm -rf ~/.guest ~/Library/LaunchAgents/tux.guest.engine.plist
set -eu
# shellcheck source=/dev/null # the node's, beside where this runs
. ./guest.conf
here=$(dirname "$0")
root=$HOME/.guest label=tux.guest.engine
mkdir -p "$root/bin" "$root/docker/cli-plugins" "$root/empty" "$root/download"

while read -r name sha256 url || [ -n "$name" ]; do
  case $name in ''|'#'*) continue ;; esac
  file=$root/download/$name
  if ! echo "$sha256  $file" | shasum -a 256 -c - > /dev/null 2>&1; then
    curl -fsSL "$url" -o "$file.part"
    echo "$sha256  $file.part" | shasum -a 256 -c - > /dev/null || {
      echo "engine: $url is not what was pinned" >&2
      exit 1
    }
    mv "$file.part" "$file"
  fi
done < "$here/engine.downloads"

rm -rf "$root/lima" && mkdir "$root/lima" && tar -xzf "$root/download/lima.tgz" -C "$root/lima"
ln -sf ../lima/bin/limactl "$root/bin/limactl"
install -m 755 "$root/download/colima" "$root/bin/colima"
tar -xzf "$root/download/docker.tgz" -C "$root/bin" --strip-components 1 docker/docker
install -m 755 "$root/download/compose" "$root/docker/cli-plugins/docker-compose"
install -m 755 "$root/download/buildx" "$root/docker/cli-plugins/docker-buildx"
tar -xzf "$root/download/task.tgz" -C "$root/bin" task

cat > "$root/env" <<EOF
# The engine's tools and socket, for task and docker: . ~/.guest/env
export PATH="$root/bin:\$PATH" COLIMA_HOME="$root/colima" DOCKER_CONFIG="$root/docker" DOCKER_HOST="unix://$root/colima/default/docker.sock"
EOF

# The only folder the VM sees is an empty one: Colima shares the home otherwise.
plist=$HOME/Library/LaunchAgents/$label.plist
mkdir -p "$(dirname "$plist")"
escaped_root=$(printf '%s\n' "$root" | sed 's/[\\&|]/\\&/g')
sed -e "s/@label@/$label/g" \
    -e "s/@cpus@/$VM_CPUS/g" \
    -e "s/@memory@/$VM_MEMORY/g" \
    -e "s/@disk@/$VM_DISK/g" \
    -e "s|@root@|$escaped_root|g" "$here/engine.plist.in" > "$plist"
launchctl bootout "gui/$(id -u)/$label" 2> /dev/null && sleep 10 || true
launchctl bootstrap "gui/$(id -u)" "$plist"

# shellcheck source=/dev/null # written above
. "$root/env"
echo "engine: starting (the first start downloads the VM's system)"
tries=0
until docker info > /dev/null 2>&1; do
  tries=$((tries + 1))
  [ $tries -lt 180 ] || { echo "engine: not up after 15 minutes" >&2; tail -20 "$root/engine.log" >&2; exit 1; }
  sleep 5
done
docker version --format 'engine: Docker {{.Server.Version}}'
