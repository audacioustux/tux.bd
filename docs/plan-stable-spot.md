# Plan: spot units that survive spot

Status: step 1 built and live (2026-12-11). Step 2 revised and built 2026-12-11 (branch spot-groups), not applied.

## What happened, 8-9 Dec

Between 00:18 and 01:55 (+06) AWS took both units' capacity back seven times (CloudTrail:
`StopInstances` by `InstanceTermination`). Each unit is one persistent spot instance of one
type (m8g.2xlarge) in one zone, so while that pool had no capacity the unit was simply down:
n7 for about 70 minutes, n8 twice. Runs that had started on them ended `lost` (69); runs not
yet started were sent again, as `remote` already does.

Spot placement scores at 01:40 (1 to 10): m8g.2xlarge alone, 1 in ap-south-1b (n7) and 3 in
1a and 1c (n8 is in 1c); with m7g.2xlarge, c8g.2xlarge and m8g.4xlarge also allowed, 9 in
ap-south-1a. Spot is stable for whoever can take what is there.

Why the units cannot take it today: a stopped spot instance keeps its type, and its disk
(the built devbox, the projects' caches) cannot leave its zone. So no flexibility is
possible until a unit stops being one particular machine.

## Step 1. Make a reclaim cost little (no new AWS resources)

- **Hold on the warning.** AWS posts a stop two minutes ahead
  (`/latest/meta-data/spot/instance-action`, and earlier, sometimes, a rebalance
  recommendation). A small timer on the unit polls it and holds the unit as `idle.sh`
  already does (slots 0): new runs go to another worker at once instead of starting and
  being cut.
- **Opt-in retry of a cut run.** `remote` already resends a run lost before it started.
  For one lost after it started, a flag (`remote --again`) sends it once more to another
  worker. Opt-in, as only the caller knows whether running it twice is safe (a check or a
  build is; a deploy may not be).
- **Say what happened.** A run cut by a reclaim ends `lost: the machine was reclaimed by
  AWS` rather than `cannot reach the machine`, so nobody hunts for a tunnel fault.

Gate: in a week of use, runs cut by reclaims are retried or never started; none is
mistaken for a fault.

Built (2026-12-09): `roles/spot/reclaim.sh` (reclaim.service), the warning in
`remote-serve`, and in `remote` the resend of what waited and `--again`. Rebalance
recommendations are not acted on yet: a hold on one that no stop follows would idle a
unit for nothing. Live at each unit's next rebuild.

## Step 2. Make a unit any type of machine, in its own zone (revised 2026-12-11)

### What 10 Dec showed

The units' journals for 10 Dec: n8 started 25 times and AWS stopped it 23 times
(`Power key pressed`, a spot stop); n7 started 30 times, 24 stopped by AWS. Neither
stopped itself while runs were going. Each stop cut what ran there.

Spot placement scores at 00:50 on 11 Dec (1 to 10, one instance, one zone):

| type | 1a | 1b | 1c | spot $/h now (a, b, c) |
| --- | --- | --- | --- | --- |
| m8g.2xlarge (both units today) | 3 | 3 | **1** | 0.137, 0.114, 0.103 |
| m7g.2xlarge | 3 | 1 | 1 | 0.141, 0.147, 0.129 |
| m6g.2xlarge | 1 | 1 | 1 | 0.129, 0.176, 0.110 |
| r8g.2xlarge | 3 | 1 | 3 | 0.139, 0.139, 0.116 |
| r7g.2xlarge | 1 | 3 | 3 | 0.160, 0.161, 0.130 |
| r6g.2xlarge | 1 | 1 | 1 | 0.155, 0.148, 0.205 |
| c8g.4xlarge | 3 | 3 | 3 | 0.181, 0.217, 0.177 |
| c7g.4xlarge | 3 | 3 | 1 | 0.196, 0.231, 0.189 |
| m7gd.2xlarge | 1 | 1 | 1 | 0.138, 0.159, 0.111 |
| m8gd.2xlarge | 3 | 3 | 3 | 0.136, 0.134, 0.115 |
| **all ten together** | **9** | **9** | **9** | |

So the type is what must vary, not the zone: in any one zone, a unit that takes whichever
of these is there scores 9. And a unit that stays in its zone keeps its disk: the built
devbox and the projects' caches (n8's are 70 GB), which the first version of this step
gave up (an image per commit, the store in S3, identity in Parameter Store). That version
is set aside, below.

### The design (after review, 2026-12-11)

Reviewed adversarially by Fable on 11 Dec (build with changes; all taken below). Sol and
MiniMax review it before anything is applied.

- **A unit is its volume.** Each unit's state is on a volume of its own: gp3, in its zone,
  its file system labelled `unit` (one machine has one unit's volume), holding Docker's data (`/var/lib/docker`: the
  built devbox image, its store and home) and the unit's identity (`/var/lib/spot`: its
  name, tunnel token and devbox host key). A new volume, filled by copying those two
  folders from the old root with Docker stopped: not a snapshot of the old root, whose
  `nixos` and `ESP` labels would make a machine with both disks boot either, and whose
  blocks would load lazily on first read. The tunnel token leaves user data.
- **A machine is disposable, and comes from an image of its system.** `spot.sh image`,
  once per revision: a small on-demand machine of the stock NixOS image builds the
  unit's system for its next start, forgets its own host keys and machine id, and
  powers off; its disk becomes the image (`create-image`). No KVM (NixOS's own image
  builders need it, and these machines have none), no S3, a few cents. A unit's machine
  boots straight into it: no build at boot, nothing fetched from GitHub or the NixOS
  cache, about two minutes from launch to serving (to be measured), one boot.
- **One Auto Scaling group per unit**: minimum 0, maximum 1, the unit's zone only, a
  launch template of the image with an explicit 16 GiB root, the metadata service as
  the account's (tokens, one hop), shutdown = terminate, and a mixed-instances policy by
  attributes: Graviton (CPU maker AWS), 8 cores, 32 to 64 GiB, current generation,
  not burstable, no accelerators, spot price at most 20% over the cheapest match (the
  owner's bound, 2026-12-11: about +12% expected, on the deeper pools).
  Allocation `price-capacity-optimized`. Capacity rebalancing off: it starts the
  replacement while the old machine still holds the volume, and the reclaim watcher
  (step 1) already uses the two-minute warning.
- **Boot order** (`group.nix`): `unit-volume.service` reads the volume's id from user data
  (`volume=vol-...`, no secrets), attaches it (retrying through `VolumeInUse` for ten
  minutes, as a reclaimed machine releases it), and waits for its device by id. `/unit`
  mounts it (`nofail`, `_netdev`, requiring that service); `/var/lib/docker` and
  `/var/lib/spot` are bound from it. `docker.service` and `docker.socket` require the
  mount and assert it (`AssertPathIsMountPoint`), so Docker never starts on an empty
  `/var/lib/docker`; the guest, idle and reclaim services require `/var/lib/spot`. A
  machine that cannot get its volume ends itself (below).
- **Every way down ends the machine and lowers the size**: `idle.sh`, a failed volume, and
  the backstop all call `terminate-instance-in-auto-scaling-group
  --should-decrement-desired-capacity`, never a poweroff (which the group would replace,
  forever if the cause stays). The backstop alarm (no processor use for 45 minutes, by the
  group's dimension) goes through a step scaling policy that sets the size to 0.
- **Wake** sets the group's size to 1, then watches the group's scaling activities for a
  few minutes and ends non-zero on a failed launch, so `remote` stops waiting at once, as
  with a refused start today. The wake key may set the size and read activities, on the
  units' groups only (setting 0 too: it cannot be conditioned away).
- **The machine role** may attach its unit's volume to its group's machines and end its
  own machine, nothing else; one role and template per unit. The metadata service stays
  at one hop, so the devbox (internal networks only, its proxy refusing 169.254/16)
  cannot use it.
- **Reclaim**: AWS ends the machine; the size is still 1, so the group starts another of
  whatever type has capacity, which takes the volume and serves again, with no caller
  needed to wake it. Runs waiting there move to another worker meanwhile (`remote`, 11 Dec).
- **Updates**: `spot.sh image` makes the revision's image and points the template at it;
  the next machine uses it.

### Costs and what is lost

The same disk as today (the unit's volume, its size); a machine's own root, 16 GiB, only
while it runs. Spot prices as above: the group takes the cheapest type with capacity,
from $0.10/h; when only a 16-core type is left, up to about $0.23/h. The images: a few GB
of snapshot each, the last three kept (under $1 a month). The old instances' disks until
their week is out: about $20 for the month. No S3.

Lost: nothing measured yet. The first start of a new revision's image is the risk; it is
tried on n8 before n7.

### Rollout and gate

n8 first (its zone scores 1 for its type today):

1. `task spot:image`: the image of the current revision (pushed first).
2. `tofu apply` with n8 `group = true`: its empty volume, role, template and group at
   size 0. The owner sees the plan and its cost first.
3. `task spot:migrate -- n8`: the old n8, if it runs, drained and stopped by the user (so
   its persistent request cannot restart it: status `instance-stopped-by-user`); a
   snapshot of its disk, and a small on-demand machine in its zone that formats the new
   volume, labels it `unit` and copies the two folders from the snapshot's volume; the
   snapshot, its volume and the machine ended. The old disk is never touched, and its
   type needs no capacity (on 2026-12-11 it had none). The apply in 2 renamed it `n8-old`; it stays declared
   (`instance = true`) until its week is out, then `instance = false` removes it.
4. Wake n8 through the group; measure wake to serving; watch a day.

The old instance and its disk stay, stopped, as the way back, for a week; then deleting
them is the owner's call. Then n7.

Gate, after a week: a reclaimed unit serves again within 10 minutes without a wake; wake to
serving under 5 minutes; no run lost to anything but a reclaim; no launch loop.

### Set aside

- **Any zone** (the first version of this step): a volume cannot leave its zone, so a
  machine would bring nothing with it: the devbox's store as an S3 binary cache, identity
  in Parameter Store, and a cold devbox after every move. The data shows one zone is enough.
- **A machine that builds its system at boot** (this step's first revision): 5 to 9 minutes
  a wake, GitHub and the NixOS cache needed at every wake, and a failed build that the
  group would replace forever. The image per revision costs one command per update.
- **Decrementing the group on AWS's warning** (`remote` would wake it again on demand):
  no unattended replacement, so no loop to guard; set aside for the unit that comes back
  by itself, with every way down ending in a decrement instead.
- **Several stopped machines of different types per unit, the root volume moved between
  them**: keeps today's quick start, but tries one type at a time, keeps a spot request
  per shell, and moves a root volume by hand; unusual enough to be a maintenance cost.

## Step 3. Fall back to on-demand (optional; the owner's money)

If a wake finds no spot capacity for N minutes, it lets the group take on-demand capacity
(the same image; m8g.2xlarge is $0.257/h in Mumbai) and switches back to spot at the next
wake. Off unless the owner turns it on, with a monthly cap.

## Order and rollout

Step 1 first: small, in `remote` and `idle.sh`, useful whatever follows. Step 2 is one unit
at a time (n8 first, as the busiest pool has n4 beside it), the old instance kept stopped
until the new one has run a day. Each step goes as one change in `roles/spot` and
`roles/remote`, applied with the owner's yes.
