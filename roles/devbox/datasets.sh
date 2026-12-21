# shellcheck shell=bash
set -eu

# Existing datasets keep their properties and contents.
ensure() {
  zfs list "$1" >/dev/null 2>&1 || zfs create -o "mountpoint=$2" "$1"
}

ensure rpool/safe/devbox none
ensure rpool/local/devbox none

prepare_devbox() {
  local name=$1 root=$2 owner=$3:users
  shift 3
  local safe=rpool/safe/devbox/$name cache=rpool/local/devbox/$name
  ensure "$safe" none
  ensure "$safe/home" "$root/home"
  ensure "$safe/workspaces" "$root/workspaces"
  ensure "$cache" none
  ensure "$cache/vm" "$root/vm"

  # Each unsnapshotted share has a flat host dataset and a path in the home.
  local slug dir part
  local -a parts owned=("$root/home" "$root/workspaces")
  while (( $# )); do
    slug=$1
    IFS=/ read -r -a parts <<< "$2"
    shift 2
    ensure "$cache/$slug" "$root/local/$slug"
    owned+=("$root/local/$slug")

    # The user must be able to write to each parent of the mount point too.
    dir=$root/home
    for part in "${parts[@]}"; do
      dir=$dir/$part
      mkdir -p "$dir"
      chown "$owner" "$dir"
    done
  done

  chown "$owner" "${owned[@]}"
  # The hypervisor creates its disk images here.
  chown microvm:kvm "$root/vm"
}
