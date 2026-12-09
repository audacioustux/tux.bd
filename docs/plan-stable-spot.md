# Plan: spot units that survive spot

Status: proposal, for the owner's review. Nothing here is built yet.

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

## Step 2. Make a unit any machine (the fix)

- **An image with the devbox built in.** The unit's system and its devbox images are
  built by Nix into an AMI (one per commit of `roles/spot`, by CI or `spot.sh image`). A
  new machine needs no first build: about two minutes from launch to the tunnel (to be
  measured), against 15 to 20 today.
- **Caches off the machine.** What the disk keeps today moves to S3 in the same region:
  the devbox's Nix store as a signed binary cache (pushed after builds, pulled on demand),
  and the projects' compiler caches where their tools speak S3 (sccache does). A machine
  then holds nothing that cannot be lost; its disk is a plain gp3 root that ends with it.
- **One Auto Scaling group per unit, size 0 or 1.** A mixed-instances policy over the
  Graviton types that fit `guest.conf` (8 cores and 32 GiB or more: m8g.2xlarge,
  m7g.2xlarge, r8g.2xlarge, r7g.2xlarge, m8g.4xlarge, c8g.4xlarge) in all three zones, allocation `price-capacity-optimized`,
  capacity rebalancing on. `remote`'s wake sets the desired size to 1 (the wake user gets
  that one permission on those groups instead of `StartInstances`); `idle.sh` ends its own
  machine with the size decremented. A reclaimed machine is replaced wherever capacity is.
- **Identity outside the image.** Each unit's tunnel token and devbox host key move from
  user data to SSM Parameter Store (SecureString), read at boot by the unit's role, so any
  machine of the group is that unit.

Costs, against today: the same spot prices per hour; S3 for the caches (tens of GB, a few
dollars a month); AMI snapshots (a few GB each, the last few kept); minus the disks paid
for while stopped (100 and 120 GiB of gp3, about $20 a month). Lost: the warm local disk.
The first build after a fresh machine pulls from S3 instead.

Gate: a unit comes back within five minutes of a reclaim, in another zone or type if need
be; wake-to-ready time and cache hit rates measured before and after.

## Step 3. Fall back to on-demand (optional; the owner's money)

If a wake finds no spot capacity for N minutes, it lets the group take on-demand capacity
(the same image; m8g.2xlarge is $0.257/h in Mumbai) and switches back to spot at the next
wake. Off unless the owner turns it on, with a monthly cap.

## Order and rollout

Step 1 first: small, in `remote` and `idle.sh`, useful whatever follows. Step 2 is one unit
at a time (n8 first, as the busiest pool has n4 beside it), the old instance kept stopped
until the new one has run a day. Each step goes as one change in `roles/spot` and
`roles/remote`, applied with the owner's yes.
