# Jumpbox

A tiny container on the Mac whose only job is reaching the other machines:
the laptop, the devbox VM (through the laptop), the iMac, and DEVBOX_2. It
holds an ssh client, the host list (`ssh_config`) and the pinned host keys
(`ssh_known_hosts`). Its own key is made on first start and kept in the
`home` volume, never in the image or this repo.

## Start

On the Mac (OrbStack), from this folder:

    docker compose up -d --build
    docker logs jumpbox            # shows the new public key, the first time

## Use

    docker exec -it jumpbox ssh devbox
    docker exec -it jumpbox ssh laptop
    docker exec -it jumpbox ssh imac
    docker exec -it jumpbox ssh devbox2    # DEVBOX_2, via the devbox and Cloudflare
    docker exec -it jumpbox sh     # a shell inside, for anything else

## Allow its key

Once per machine, add the public key (`docker exec jumpbox cat .ssh/id_ed25519.pub`):

- laptop: `~/.ssh/authorized_keys` of audacioustux;
- devbox: `authorizedKeys` of the devbox in the laptop's `nixos/features.local.nix`;
- iMac: `~/.ssh/authorized_keys` of audacioustux;
- DEVBOX_2 (user adventor): that machine's `~/.ssh/authorized_keys`. The devbox
  needs `cloudflared`, and its first use prints a Cloudflare Access sign-in link.

## Change

Add or change a host in `ssh_config` (and its key in `ssh_known_hosts`), then
`docker compose up -d --build`. The key and known_hosts in the volume stay.
Remove everything, key included: `docker compose down -v`.
