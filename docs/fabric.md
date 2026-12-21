# Fabric: hosts, tunnels and access

For the proposed move off laptop-dependent execution, see the [agent platform design](agent-platform/README.md). The inventory below is historical.

Status (2026-11-30): phase 1 done. ssh-3 and ssh-5 are set up in the dashboard
and wait for their tokens. ssh-4 is built and tested, and waits to be started on
the Mac; the heavy commands of relay's jobs go to it.

## Goal

Every machine reachable by one canonical name, from anywhere, behind one
identity check, with one Cloudflare account as the fabric that connects them.
Bulk traffic between machines at home stays on the home network. Each devbox
is built from the same recipe, so relay can spread its jobs over them.

## Decisions so far (the owner's words, 2026-11-30)

- "all should be `<TUNNEL_NAME>.audacioustux.com`"
- "all ssh access should go through cloudflare tunnel"
- "rename the tunnels too... all with `ssh-<n>`"
- A devbox on the MacBook too, "so that we can offload jobs here from relay",
  and "cloudflare one / tunnel would be the fabric connecting all the hosts
  under one account".

## Hosts and tunnels

The [n9 development host](../nodes/n9/README.md) is separate from the worker pool. It uses SSH through EC2 Instance Connect Endpoint, not a numbered Cloudflare tunnel.

One tunnel per ssh endpoint, named `ssh-<n>`, with one public hostname,
`ssh-<n>.audacioustux.com`, routed to that endpoint's sshd. One label under
the zone, so Cloudflare's Universal certificate covers it; numbers are never
reused.

| Tunnel | Host | Connector runs on | Route | Status |
|---|---|---|---|---|
| `ssh-1` | laptop (NixOS host) | laptop, `cloudflared.nix` | `ssh://localhost:22` | connected; was TUXBOX |
| `ssh-2` | Mac mini (remote) | Mac mini | `ssh://localhost:22` | connected, login not tested; was DEVBOX_2 (`tickify.tux.bd`) |
| `ssh-3` | devbox `main` (VM on the laptop) | the laptop, `tux.cloudflared.extraTunnels` | `ssh://localhost:2222` | DEVBOX_1 renamed; token pending |
| `ssh-4` | n4, devbox on the MacBook | its own container, `../roles/guest` | `ssh://devbox:2222` | connected; a worker for `remote` |
| `ssh-5` | iMac (backup target) | iMac, `../roles/tunnel/setup-ubuntu.sh` | `ssh://localhost:22` | created; token pending |
| `ssh-6` | n5, devbox on a second Mac | its own container, `../roles/guest` | `ssh://devbox:2222` | to be created; in ssh-4's Access app, so the same service token serves both |
| `ssh-7` | n6, devbox on the Mac mini | its own container, `../roles/guest` | `ssh://devbox:2222` | to be created; in ssh-4's Access app, like ssh-6 |
| `ssh-8`, `ssh-9` | n7, n8: spot units in AWS | their own containers, `../roles/spot` | `ssh://devbox:2222` | OpenTofu makes the tunnels, names and Access apps; the service token "pool from dev" |

Renaming a tunnel keeps its ID and token, so ssh-1 and ssh-2 change only in
the dashboard. A new tunnel's token goes in a root-only file on its host
(`/persist/cloudflared/token` on NixOS), never in a repository.

The laptop's HTTP echo (`echo.tux.bd`) was retired on 2026-11-30: route, DNS
record, and the Docker Swarm stack behind it. `devbox.nobinalo.com`, TheGrid's
former devcontainer tunnel, is in the separate nobinalo account; it is retired or
moved (open question 2).

## Access: who may reach what

- Every `ssh-<n>` hostname has a Cloudflare Access application. Its policy
  allows the owner's identity only (one email), with MFA (open question 3), and sessions of a set length.
- Clients connect with `cloudflared access ssh --hostname %h` as the ssh
  ProxyCommand; the first use opens the Access sign-in.
- sshd stays key-only everywhere. Optionally, Access issues short-lived ssh
  certificates after sign-in and sshd trusts its CA, so no long-lived user key
  exists at all (open question 4).
- Nothing listens for ssh on a public address. On the home network, direct
  key-only ssh stays as the fallback for when Cloudflare or the internet is
  down; it is never forwarded from outside.

## Traffic between machines

- Bulk, at home: direct on the LAN, not through Cloudflare (it would cross the
  internet uplink twice). This is the laptop -> iMac backup (syncoid, raw ZFS
  sends; `roles/backup-sender`).
- heavy commands, laptop's devbox -> `n4`: through `ssh-4`, with an Access service
  token. A service token is a secret: it lives in a private file on the sender,
  like the tunnel tokens.
- devbox -> Mac mini: through `ssh-2`, with the devbox's own key
  (`~/.ssh/ssh-2_ed25519`) and, for unattended use, a service token.

## The MacBook: two containers (owner, 2026-11-30)

    MacBook (OrbStack)
    ├─ jumpbox     cloudflared access  ──► ssh-1 .. ssh-5
    └─ mac devbox  connector ssh-4  ◄── ssh from anywhere (heavy commands)

- The jumpbox (`../jumpbox/`): a tiny Alpine container with an ssh client and
  cloudflared (pinned release, checksum-verified). It reaches every
  `ssh-<n>` through Access, with direct `*-lan` entries as the fallback at
  home. Its key lives in a volume, never in the repo. Outbound only.
- The Mac devbox (`../roles/guest`): plain containers, not an OrbStack machine,
  which would share the Mac's files and could run commands on macOS. The devbox
  has no privileges, no Mac folders and no token, and its only way out is a
  proxy that refuses private addresses, so it cannot reach the Mac, the home
  network or private company ranges. `check.sh` proves that on the Mac itself.
- The constraint: the MacBook is enrolled in an employer's Cloudflare One.
  A device's WARP client belongs to one Zero Trust org only, so
  the Mac cannot join this fabric through WARP, and that org's Gateway blocks
  newly seen domains (`box.tux.bd` was blocked as "only recently observed").
  `audacioustux.com` itself passes. Two things to test before building on it:
  (a) a cloudflared connector running on the Mac reaches Cloudflare's edge;
  (b) `ssh-<n>.audacioustux.com` is not blocked from the Mac. If (a) fails, the
  Mac devbox is reached over the LAN at home only.

## Heavy commands on another machine

relay, its queue and its accounts stay on the laptop's devbox. Type checks, test
suites and their databases run on `n4` through `remote` (`../roles/remote`), so
the workers hold no account and no secret. At home and away it goes through
`ssh-4`.

## Phases

Each phase starts on the owner's go-ahead.

0. Test the Mac: a throwaway cloudflared connector and a test hostname
   (`ssh-0.audacioustux.com`, deleted after) answer (a) and (b) above.
1. Canonical names for what exists: rename TUXBOX -> `ssh-1` and DEVBOX_2 ->
   `ssh-2`; add their `audacioustux.com` routes and Access apps; delete
   DEVBOX_1; decide the echo service. tux.bd: `cloudflared.yml`, ssh configs,
   READMEs follow. Old `*.tux.bd` routes stay until the new ones are proven,
   then go.
2. `ssh-3`: a connector inside devbox `main` (token on the laptop, shared into
   the VM read-only), with its route and Access app.
3. `ssh-4`: the Mac devbox (`../roles/guest`) and its
   connector. Then the Mac devcontainer is deprovisioned and `jumpbox/` is
   removed from tux.bd.
4. `ssh-5`: the iMac's connector and Access app.
5. Heavy commands on `n4`, through `remote`.
6. Retire the `*.tux.bd` hostnames.

## Phase 1 result (2026-11-30, in the dashboard through Chrome)

- Zones audacioustux.com, tux.bd, nobinalo.com and anydrop.me are all in the
  one account. Answers open question 5; and `devbox.nobinalo.com` (question 2)
  is in this account too, as tunnel DEVBOX.
- TUXBOX renamed `ssh-1` (b74e6a03-6f87-4be8-bce7-65b3127bab3e), DEVBOX_2
  renamed `ssh-2` (30e94df5-9dae-4aed-969c-d5b00f6d2dc9); both healthy, 1 replica.
- Access applications `ssh-1` (ssh-1.audacioustux.com and box.tux.bd) and `ssh-2`
  (ssh-2.audacioustux.com), 24 hours, with the reusable policy "DEVBOX_2 SSH
  owner" (read: one rule, Allow, the owner's one email). Made before the routes,
  so no new name was ever exposed without Access.
- Routes ssh-1 and ssh-2 -> `ssh://localhost:22`, with their DNS records.
- From the MacBook: both new names reach the Access login; box.tux.bd is still
  blocked by its employer's Gateway. Login through ssh-1 works end to end from
  the MacBook (the owner signed in through Access; sshd answered
  audacioustux-lap-hp1). ssh-2 is not logged into yet.
- Not deleted: DEVBOX_1 (54f24e67..., down, 0 replicas, dev.tux.bd). Untouched:
  DEVBOX (5afe3290-06b6-4a82-9461-add97160816a, down, devbox.nobinalo.com and
  the private CIDR 192.168.215.0/24), the Mac devcontainer's tunnel.

## ssh-3 and ssh-5 (2026-11-30, in the dashboard through Chrome)

- DEVBOX_1 renamed `ssh-3` (54f24c67-4428-4c53-bd17-7861248eebb3) instead of
  deleted; route ssh-3.audacioustux.com -> `ssh://localhost:2222`. Its old
  dev.tux.bd route points there too, so the `ssh-3` Access app covers both.
- `ssh-5` created (a44df012-accd-4be7-89af-06723cdbe616), with its route and app.
- ssh-3's connector runs on the laptop, not in the VM as first planned: the
  developer has passwordless sudo in the VM, so a token there would be readable
  by any agent or job.
- Tokens are placed by the owner: `task n1:token -- ssh-3` on the
  laptop (rotate ssh-3's first: the old token is in an old `.env`), and
  `sudo roles/tunnel/setup-ubuntu.sh ssh-5` on the iMac.
- `ssh-4`: the owner's go-ahead on 2026-11-30, for an unprivileged, isolated
  container. DEVBOX (5afe3290-06b6-4a82-9461-add97160816a) renamed; route
  ssh-4.audacioustux.com -> `ssh://devbox:2222`; its Access app also covers the
  old devbox.nobinalo.com. Its private route 192.168.215.0/24 was deleted.
  Rotate its token before use. No proxy around the employer's filter, by the laptop or otherwise.

## Web servers on the devbox (written 2026-11-30, off)

`dev-3-<port>.audacioustux.com` reaches a web server in devbox `main` through the
`ssh-3` tunnel. To turn it on, in this order:

1. Place `ssh-3`'s token (above).
2. Access application `dev`: `dev-*.audacioustux.com`, the owner-only policy,
   24 hours. Note its Application Audience (AUD) tag.
3. On tunnel `ssh-3`, after its other routes: `*.audacioustux.com` ->
   `http://localhost:2280`, with "Protect with Access" set to that application.
   Names with their own DNS record (`www`, `ssh-<n>`) keep it; every other name
   then reaches the connector, which refuses it without that Access login.
4. In `features.local.nix`, uncomment the three lines in the example (wildcard
   ingress with the AUD tag, `packages`, `web`); switch at a stopping point,
   because the devbox restarts.

Tested 2026-11-30 without turning it on: with it off, the devbox's system is
unchanged; the proxy serves an allowed port with Host `localhost:<port>` and
answers 404 for databases, ports outside 3000-9999 and look-alike names;
cloudflared matches `ssh-3` before the wildcard. Not tested: Access, live reload
(websockets), and the forwarded port itself.

## Old names (2026-11-30)

Removed, each with its route, DNS record and Access entry: box.tux.bd,
dev.tux.bd, devbox.nobinalo.com and echo.tux.bd. The Access policy "DEVBOX_2 SSH
owner" is now "owner". tickify.tux.bd goes once a login through ssh-2 is tested.
ssh-3 and ssh-5 are connected; a login through ssh-3 works. The `dev` Access app
and the wildcard route on ssh-3 exist; nothing listens behind them yet.

## Dashboard work (the owner, or an agent in the dashboard)

Per phase: create or rename the tunnel; add the public hostname route
`ssh-<n>.audacioustux.com` -> `ssh://localhost:22`; add the Access application
with the owner-only policy; hand over the new tunnel's token to be placed on
its host. Afterwards, delete the old route and DNS record.

## Open questions

1. TUXBOX's HTTP echo: retired 2026-11-30.
2. `devbox.nobinalo.com`: retired 2026-11-30.
3. Require MFA in the Access policies?
4. Short-lived ssh certificates from Access, or keys?
5. Are `audacioustux.com` and `tux.bd` in the same Cloudflare account? (Same
   name servers, stan and ariadne, suggest so.)
