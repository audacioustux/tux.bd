# Plan: spot units that survive spot

Status: step 1 built and live (2026-12-11). Step 2 revised 2026-12-11 for review, not built.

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

### The design

- **A unit is its volume.** Each unit's state moves to a volume of its own (gp3, in its
  zone, today's size): Docker's data (`/var/lib/docker`: the built devbox image, its store
  and home) and the unit's identity (`/var/lib/spot`: its name, tunnel token and devbox
  host key). It is made from a snapshot of the unit's root volume today, so nothing is
  built or fetched again; it is mounted by its volume id (its file system's label is the
  stock image's, `nixos`), at `/unit`, with those two folders bound from it. The tunnel
  token leaves user data, where anyone who may read launch templates could see it.
- **A machine is disposable.** One Auto Scaling group per unit: minimum 0, maximum 1, the
  unit's zone only, a launch template of the stock NixOS image (as today), and a
  mixed-instances policy by attributes: arm64, 8 to 16 cores, 32 to 64 GiB, current
  generation, not burstable (the ten types above, and new ones as AWS adds them).
  Allocation `price-capacity-optimized`. Capacity rebalancing off: it starts the
  replacement while the old machine still holds the volume, and the reclaim watcher (step
  1) already uses the two-minute warning.
- **Boot.** User data (per unit, no secrets: the unit's name, the revision, the volume id)
  attaches the volume, waiting while a reclaimed machine still releases it (a minute or
  two), then does what today's first start does: `nixos-rebuild boot` at the revision and
  a reboot. The unit's system mounts the volume and starts Docker after it. The machine
  role may attach that one volume and end its own machine, nothing else; the metadata
  service stays at one hop, so the devbox (a container) cannot use the role.
- **Wake** sets the group's desired size to 1 (the wake key may do that, on the units'
  groups only, instead of `StartInstances`). Two wakes at once are still one machine.
- **Idle**: `idle.sh` ends its machine with the size decremented
  (`terminate-instance-in-auto-scaling-group --should-decrement-desired-capacity`). The
  backstop alarm (no processor use for 45 minutes) moves from the instance to the group,
  and sets the size to 0.
- **Reclaim**: AWS ends the machine; the size is still 1, so the group starts another of
  whatever type has capacity, which takes the volume and serves again, with no caller
  needed to wake it. Runs waiting there move to another worker meanwhile (`remote`, 11 Dec).
- **Updates**: the revision is in the launch template; each new machine builds it.
  `spot.sh` sets it and, for a running machine, rebuilds in place as today.

### Costs and what is lost

The same disk as today (the unit's volume replaces the root it was); a machine's own root,
about 10 GiB, exists only while it runs. Spot prices as above: the group takes the
cheapest type with capacity, from $0.10/h; when only a 16-core type is left, up to about
$0.23/h. The snapshots for the move, kept a week as the way back: a few dollars once. No
S3, no images of our own.

Lost: speed of a wake. Each wake is a new machine: the stock image boots, builds the
unit's system (most of it from the NixOS cache) and boots again, against starting a
stopped machine today. To be measured; if it is too slow, an image of the unit's system
(the set-aside version's first part) can come later on its own.

### Rollout and gate

n8 first (its zone scores 1 for its type today). Stop it, snapshot its root, make the
volume, apply the group at size 0, point n8's wake at the group, wake it and measure. The
old instance stays stopped with its root, as the way back, until the new n8 has run a
week; then deleting it is the owner's call. Then n7.

Gate, after a week: a reclaimed unit serves again within 10 minutes without a wake; wake to
serving measured, under 6 minutes; no run lost to anything but a reclaim.

### Set aside

- **Any zone** (the first version of this step): needs a machine to bring nothing with it,
  so an image per commit, the devbox's store as an S3 binary cache, and identity in
  Parameter Store; a cold first build after every move. The data shows one zone is enough.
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
