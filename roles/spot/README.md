# spot: workers in AWS that run only while there is work

Spot machines in AWS, called units (`n7`, `n8`), each a worker for `remote`
(`../remote`) like n4: the same devbox in the same three containers
(`../guest`), on NixOS with the newest kernel. A unit stops itself after 15
minutes with nothing to do; `remote` starts it again when runs wait and no
worker has room. Free workers come first, so the units take only the overflow.

    remote ──► n4, n5 (always there) ──► full, and runs wait ──► wake n7 ──► n7 takes the next runs
                                                     n7 idle for 15 minutes ──► n7 stops itself

| File | What |
|---|---|
| `main.tf`, `aws.tf`, `cloudflare.tf` | OpenTofu: the units, their tunnels, names and Access, and the account's defaults |
| `user-data.sh` | a unit's first start: its identity, then `nixos-rebuild` to `unit.nix` and a reboot |
| `flake.nix`, `unit.nix` | the unit's system: kernel `linuxPackages_latest`, Docker, `guest.service`, `idle.timer` |
| `guest.sh` | at every start: build and start the devbox (`compose.yaml`, `guest.conf`), prove isolation (`../guest/check.sh`), then the tunnel |
| `devbox.yaml` | what a unit's devbox has beyond `../guest`: Docker's syscall filter plus io_uring and a process's own performance counters (`unit.nix`), 1 GiB of locked memory for io_uring's buffers, and 1 GiB of /dev/shm. n4 keeps the defaults |
| `lanes.json` | each unit's lanes: more containers beside its devbox, each a service in `devbox.yaml` with a name in Cloudflare and a port on the laptop. `bpf`, on n7: the devbox's store, home and slots, its own network namespace, and logins that hold BPF and NET_ADMIN (and nothing else), so its runs can load eBPF programs and make network devices there; its filter has no performance counters |
| `idle.sh` | each minute: nothing running or waiting for 15 minutes, so hold, look again two minutes later, and power off (a stop) |
| `reclaim.sh` | AWS's two-minute warning of a spot stop: hold the unit (slots 0) and tell the devbox, so what waits there goes to another worker and a run cut says why (`remote --again` runs one once more) |
| `group.tf`, `group.nix`, `unit-volume.sh`, `spot-end.sh`, `image-data.sh` | a unit that is an Auto Scaling group's machine (below, and `../../docs/plan-stable-spot.md`, step 2): any Graviton type with spot capacity in its zone, from an image of its system, its state on a volume of its own |
| `spot.sh`, `operator/`, `Taskfile.yml` | everything above, from the laptop's admin account: `task spot:…`; `task spot:check` needs no credentials (CI runs it) |

## What it costs (Mumbai, December 2026)

| | per unit |
|---|---|
| m8g.2xlarge spot (8 cores, 32 GiB), while running | about $0.11 an hour (on-demand $0.26, the most it can cost) |
| its public IPv4 address, while running | $0.005 an hour |
| 64 GiB gp3 disk, always | $5.84 a month |
| two CloudWatch alarms | $0.20 a month |
| Instance Connect Endpoint, budget, Cloudflare | nothing |

Two units stopped: about $12 a month. Each hour one runs: about 12 cents. A
budget warns by email past $37.50, $75, and a forecast of $75 a month;
nothing stops on its own account, so watch the email.

## Once

1. `task spot:login` as an administrator: `aws login --remote`, with the aws this
   folder pins (the laptop's own is older and has no `login`).
2. A Cloudflare API token, made in the dashboard (My Profile, API Tokens), that may:
   Account: Cloudflare Tunnel (edit), Access: Apps and Policies (edit), Access:
   Service Tokens (edit); Zone `audacioustux.com`: DNS (edit), Zone (read).
3. `task spot:setup`: an ssh key for the units' hosts (`~/.ssh/spot_admin`), the
   token, hidden, and the email for the budget's warnings, to `~/.config/tux.bd`
   (mode 700).
4. `task spot:plan`, then `task spot:apply`, which shows the plan and asks. A
   new unit builds what `origin/main` has, so push first.
5. `task spot:place` (sudo): for dev, each unit's forward on `127.0.0.1:22NN`,
   its devbox host key, its line in `address` (at its first placement only:
   which workers every project uses is dev's to change after), its wake
   script, and the two secrets these need (a service token for Access, a key
   that may only start the units), which only dev can read. A lane gets a
   forward on its port, the host key and the wake under `UNIT-LANE`, and no
   line in `address`: a project that uses it lists it in a folder of its own
   (`REMOTE_HOME`, ../remote). dev's `aws` comes from `../account`.

A unit's first start takes 10 to 20 minutes: the new system, a reboot, then the
devbox's images. Later starts take one or two.

## Day to day

- `task spot:status`: each unit's state; `remote --status` (as dev) says
  "asleep" for a stopped one.
- `task spot:start -- n7`, `task spot:stop -- n7`: by hand. A stop cuts off what
  runs; the unit stops itself when idle anyway.
- `task spot:ssh -- n7`: root on the unit's host, through the endpoint, with
  `~/.ssh/spot_admin`. On it: `journalctl -u guest -u idle -u reclaim`,
  `systemctl stop idle.timer` to keep it up while looking.
- More units: a line in `units` (`main.tf`), then plan, apply, place.
- A lane: an entry in `lanes.json` and its service in `devbox.yaml`, then plan,
  apply, place, and the unit's `nixos-rebuild` and restart. Its runs reach the
  unit's kernel: only for a unit one project has alone.

## How it holds together

- **Identity, once.** User data carries the unit's name, its tunnel's token and
  its devbox's ssh host key (made by OpenTofu, so dev knows it before the first
  start). The stock image's first start writes them to `/var/lib/spot`
  (root only) and builds `unit.nix`; that system reads no user data again.
  OpenTofu ignores later changes to user data and to the stock image: a unit
  is not replaced to follow them.
- **Updates** take effect at a unit's next start (`guest.service` is not
  restarted by a switch). At every start the tunnel stays down until the devbox
  is built from this system and checked, and at every stop it goes down first,
  so no run starts on a devbox about to be replaced. For now by hand:
  `task spot:ssh -- n7 nixos-rebuild boot --flake github:audacioustux/tux.bd/main?dir=roles/spot#unit`.
  Next: units that update themselves to commits whose checks passed.
- **Stopping.** After 15 idle minutes a unit holds (slots 0: a run that arrives
  waits, and is seen), looks again two minutes later, and powers off; a run
  that still arrives as it goes is sent to another worker, as nothing of it ran.
  Spot capacity can be taken back: AWS then stops the unit (its disk stays) and
  starts it again when there is room; what ran there ends with 69. A unit that
  stops itself waits to be woken.
- **When it goes wrong**, it still stops. A first start that fails, or takes
  more than 90 minutes, powers off. Outside the machine, CloudWatch stops a unit
  that fails its status checks for 15 minutes, or that has used next to no
  processor for 45. `remote` wakes the other unit when one does not come up,
  and one that failed three wakes in a row only once an hour.
- **Isolation**, as on every guest: the devbox reaches the internet only
  through the proxy, which refuses private and link-local addresses, so not the
  metadata service, which also answers only one hop away. The security group
  lets in only ssh from the endpoint; the unit has no AWS role.
- **Secrets**: OpenTofu's state holds the tunnel tokens, host keys, the service
  token and the wake key, in `~/.local/state/tux.bd/spot` (mode 700), outside
  the repository. `spot.sh` never prints them; `place` writes dev's straight
  to dev's files. Agents that run `remote` can read the wake key: it can start
  the units, which then stop on their own.
- **Removing** a unit: its line out of `units`, then plan and apply. Check
  `task spot:status` afterwards for a spot request left open.

## Units that are a group's machine

A unit with `group = true` in `units` is not one machine but an Auto Scaling
group of size 0 or 1 (`group.tf`): any Graviton type of 8 cores and 32 to 64
GiB, at most 20% over the cheapest, with spot capacity in its zone, so AWS's taking one back costs a few
minutes instead of the hours one type alone can be short (placement scores of 1
to 3 a type, 9 for them together, 2026-12-11).

- **The unit is its volume**: Docker's data and `/var/lib/spot`, on a gp3 volume
  labelled `unit` that no plan destroys. A machine attaches it at start
  (`unit-volume.sh`); Docker, the guest, idle and reclaim cannot start without it.
- **A machine comes from an image** of `#unit-group` (`task spot:image`, once per
  revision, the newest three kept): no build at boot. Then `task spot:apply`
  points the template at it; the next machine starts it.
- **Waking** sets the size to 1 and reports a launch AWS could not make, so
  `remote` stops waiting. **Every way down ends the machine and sets the size to
  0** (`spot-end`): idle, a machine that cannot have its volume, and CloudWatch
  for 45 idle minutes or 15 of failed status checks. A machine that powered off
  would be replaced. AWS taking one back leaves the size at 1: the group starts
  another, which takes the volume and serves again unasked.
- **Its machine has a role**: it may attach its unit's volume and end itself,
  nothing else; the devbox cannot reach the metadata service.
- **Moving a unit** onto its group: `group = true` (keeping `instance`), `task
  spot:image`, `task spot:apply` (its empty volume and group; the old machine
  renamed `NAME-old`), `task spot:migrate -- NAME` (drains the old machine if it
  runs and stops it by hand, so its spot request cannot start it again; then a
  small machine in its zone copies Docker's data and its identity from a snapshot
  of its disk to the volume, so the old machine is never touched and its type
  needs no capacity), `task spot:place`. A migrate cut short
  is run again: it makes the copy anew, and never touches a volume that has
  served as the unit (the guest marks it).
- **Moving back**, while the old machine is kept: `task spot:stop -- NAME`
  (size 0), `./spot.sh state rm 'aws_ebs_volume.unit["NAME"]'` (no plan
  destroys the volume; it stays in AWS until removed by hand), `group = false`,
  `task spot:apply` (the group goes; the old machine is `NAME` again), `task
  spot:place`. The old machine has the unit as it was at the move. The old machine
  stays, stopped, as the way back; `instance = false` removes it later.

## To see once, after the first apply

What the documentation suggests but this account has not shown yet:

- `task spot:ssh -- n7 systemctl poweroff`, then `task spot:status`: stopped, and
  its spot request `disabled` (not restarted by AWS); `task spot:start -- n7`
  starts it.
- The wake key starts a unit (dev's `~/.local/share/remote/wake/n7`).
- The CloudWatch alarms reach `OK` while a unit works, and stop one (test with
  `aws cloudwatch set-alarm-state --state-value ALARM`).
