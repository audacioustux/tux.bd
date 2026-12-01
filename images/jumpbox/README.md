# Jumpbox

A small container whose only job is reaching the owner's machines, so that the
computer it runs on holds no key to them. It has an ssh client, cloudflared, the
list of machines (`ssh_config`) and their pinned host keys (`ssh_known_hosts`).
Its key is made once, with a passphrase, and stays in its volume; an ssh agent
keeps it in memory for eight hours. It shares no folder and no network with
`n4`, which runs agents' code and must never hold a key.

## Start

From this folder:

    docker compose up -d --build
    docker compose exec jumpbox keygen     # asks for a passphrase, prints the public key

Allow that public key on each machine (below), once.

## Use

    docker compose exec jumpbox ssh laptop     # or dev, imac, mini, n4, ci
    docker compose exec jumpbox bash

At home it connects directly; elsewhere, and always for `mini` and `n4`, through
Cloudflare: the first use prints a sign-in link to open in any browser.

## Allow its key

| Machine | Where |
|---|---|
| laptop | `users.users.audacioustux.openssh.authorizedKeys` in `../../nodes/n1/configuration.nix` |
| dev | `tux.accounts.dev.authorizedKeys` in n1's `features.local.nix` |
| n4 | `../devbox/authorized_keys`, then rebuild n4 |
| imac, mini, ci | that account's `~/.ssh/authorized_keys` |

## Change

A machine: edit `ssh_config` and `ssh_known_hosts`, then `docker compose up -d
--build`. Remove everything, key included: `docker compose down --volumes`.
