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
root=$HOME/.guest label=tux.guest.engine
mkdir -p "$root/bin" "$root/docker/cli-plugins" "$root/empty" "$root/download"

fetch() { # URL SHA256 NAME: download once, keep only what matches
  f=$root/download/$3
  if ! echo "$2  $f" | shasum -a 256 -c - > /dev/null 2>&1; then
    curl -fsSL "$1" -o "$f.part"
    echo "$2  $f.part" | shasum -a 256 -c - > /dev/null || { echo "engine: $1 is not what was pinned" >&2; exit 1; }
    mv "$f.part" "$f"
  fi
}
g=https://github.com
# buildx and the static Docker CLI publish no macOS checksum: these are of the
# files as downloaded on 2026-12-04.
fetch $g/lima-vm/lima/releases/download/v2.3.0/lima-2.3.0-Darwin-arm64.tar.gz b7af444bd8f91d3c307477e562f2cf3bd7595d62b9429185e4fa841563578cfc lima.tgz
fetch $g/abiosoft/colima/releases/download/v0.10.3/colima-Darwin-arm64 980ad8bf61a4ca370243f4cb41401a61276dcd2c2502bee7b9b86f9250169f34 colima
fetch https://download.docker.com/mac/static/stable/aarch64/docker-29.10.1.tgz c4fc3a3afe720b76a23d499a8f43d5b9774a09f7b85f1af75d9005b32a7b2cf4 docker.tgz
fetch $g/docker/compose/releases/download/v5.8.1/docker-compose-darwin-aarch64 775ddf9cfad37b21a29dd83707481d3806c2a83ed2139bc5f19543857d341d81 compose
fetch $g/docker/buildx/releases/download/v0.39.1/buildx-v0.39.1.darwin-arm64 7a7f10602f0826d36b046e8db012b4cbfaa4ba56f9d2a5d374fe5bb7ae864fc4 buildx
fetch $g/go-task/task/releases/download/v3.55.0/task_darwin_arm64.tar.gz d6629cdfda5a490e4290e8cba9641c12fe50c7a821689462fc76a1b83ade4c82 task.tgz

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
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/caffeinate</string><string>-i</string>
    <string>$root/bin/colima</string><string>start</string><string>--foreground</string>
    <string>--vm-type</string><string>vz</string>
    <string>--cpu</string><string>$VM_CPUS</string>
    <string>--memory</string><string>$VM_MEMORY</string>
    <string>--disk</string><string>$VM_DISK</string>
    <string>--mount-type</string><string>virtiofs</string>
    <string>--mount</string><string>$root/empty</string>
  </array>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$root/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>COLIMA_HOME</key><string>$root/colima</string>
    <key>DOCKER_CONFIG</key><string>$root/docker</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>60</integer>
  <key>StandardOutPath</key><string>$root/engine.log</string>
  <key>StandardErrorPath</key><string>$root/engine.log</string>
</dict></plist>
EOF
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
