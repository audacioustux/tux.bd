# Jumpbox

A tiny container on the Mac whose only job is reaching the other machines,
each through its own Cloudflare tunnel behind Access (`../docs/fabric.md`):
`ssh-1` laptop, `ssh-2` DEVBOX_2, `ssh-3` devbox, `ssh-4` Mac devbox, `ssh-5`
iMac. It holds an ssh client, cloudflared, the host list (`ssh_config`, with
direct `*-lan` entries as the fallback at home) and the pinned host keys
(`ssh_known_hosts`). Its own key is made on first start and kept in the
`home` volume, never in the image or this repo.

## Start

On the Mac (OrbStack), from this folder:

    docker compose up -d --build
    docker logs jumpbox            # shows the new public key, the first time
    docker exec -it jumpbox ssh-keygen -p -f .ssh/id_ed25519   # set a passphrase on it

## Use

    docker exec -it jumpbox ssh laptop     # or ssh-1; likewise devbox2, devbox, macbox, imac
    docker exec -it jumpbox ssh devbox-lan # at home, without Cloudflare

The first connection to each prints a Cloudflare Access link: open it, sign in
(tanjimhossain.pro@gmail.com), and the session lasts as long as its policy says.
    docker exec -it jumpbox sh     # a shell inside, for anything else

## Allow its key

Once per machine, add the public key (`docker exec jumpbox cat .ssh/id_ed25519.pub`):

- laptop: `~/.ssh/authorized_keys` of audacioustux;
- devbox: `authorizedKeys` of the devbox in the laptop's `nixos/features.local.nix`;
- iMac: `~/.ssh/authorized_keys` of audacioustux;
- DEVBOX_2 (user adventor): that machine's `~/.ssh/authorized_keys`.

The `ssh-<n>` hostnames exist once their phase of `../docs/fabric.md` is done.

## Change

Add or change a host in `ssh_config` (and its key in `ssh_known_hosts`), then
`docker compose up -d --build`. The key and known_hosts in the volume stay.
Remove everything, key included: `docker compose down -v`.
