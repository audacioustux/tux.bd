# Where OMP runs

**Disconnecting your laptop leaves the agent running. Losing the EC2 instance does not.**

[Connect to n9](../../nodes/n9/README.md#use-and-recovery) · [Restore a backup](../../nodes/n9/README.md#workspace-backups) · [Run checks elsewhere](workflows.md)

## Stockholm · NixOS on ARM64 Spot

```mermaid
flowchart TB
    accTitle: How a developer reaches OMP on n9
    accDescr: The client connects over private SSH to Zellij on n9. OMP runs tools locally, stores work on EBS and sends model requests to OmniRoute outside AWS.
    client[Developer laptop] -->|SSH via EC2 endpoint| console[Zellij on n9]
    console -->|hosts| agent[OMP on n9]
    agent -->|runs locally| tools[Builds and tests]
    agent -->|saves work| disk[(Encrypted EBS)]
    agent -->|requests inference| gateway[OmniRoute · Contabo]
```

Use SSH or [sign in through Cloudflare Access and Zellij](access.md). The team viewer shows a separate status screen, not the owner’s terminal. [Zellij Web](../../nodes/n9/host/workspace.nix) listens on loopback only. Keep the browser relay and DevTools private. Use n9’s headless Chromium for routine checks. An approved iMac browser session still depends on the iMac and its connection.

The [network](../../nodes/n9/network.tf) admits SSH from the endpoint’s security group. The [host firewall](../../nodes/n9/host/imds.nft) blocks non-root access to instance metadata. Keep AWS administration, backup access and CI runner credentials out of the agent account.

## What survives a failure?

```mermaid
flowchart TB
    accTitle: Two recovery paths for n9
    accDescr: Auto Scaling seeks capacity in the same zone. If a replacement launches, it checks the original disk before starting services. A snapshot restore ends at offline inspection.
    host[Spot interruption] -->|Auto Scaling| launch{Host launched?}
    launch -->|No| wait[Check group activity]
    launch -->|Yes| check{Disk verified?}
    check -->|Yes| open[Start workspace services]
    check -->|No| stop[Keep services offline]
    disk[Disk or zone loss] -->|restore snapshot| copy[Isolated copy]
    copy -->|verify files| inspect[Inspect offline]
```

| Failure | Operator action |
| --- | --- |
| Client or tunnel dropped | Reconnect to the live Zellij session. Don’t start a second job. |
| Model gateway unavailable | Check connectivity and credentials. Switching models on the same gateway won’t fix an outage. |
| Instance lost | [Auto Scaling](../../nodes/n9/group.tf) needs capacity in the same zone at or below $0.14/h. After [disk verification](../../nodes/n9/host/volume.sh), a configured profile reopens the `n9` conversation, not every pane. |
| Disk or zone lost | Apply `running=false`. Confirm the old host and attachment are gone. Never force-detach. [Restore an isolated copy](../../nodes/n9/README.md#workspace-backups) and inspect it offline. |

A restored disk has a new ID but the old marker and credentials. Boot rejects that mismatch. Using the copy requires an explicit infrastructure change and credential rotation. There is no automatic zone failover.

Before resuming, compare dirty files, running jobs and the destination’s history. If a push or deploy may have succeeded, **check the destination before retrying**. A transcript records intent, not the outcome.

[Daily snapshots](../../nodes/n9/backup.tf) cover the 128 GiB workspace, including credentials, not the disposable root disk. The policy keeps seven. Manual snapshots stay until deleted. An isolated restore verifies files, not automatic failover or the age of missing writes.

## What still needs proof

- **Availability.** One zone, one writer, no automatic On-Demand fallback. Measure from loss of service to useful progress, including capacity waits, operator time and gateway outages. Count overlaps once, split at UTC midnight. The target is at most 30 minutes per day, not per interruption. Client-only outages count separately.
- **Replacement.** [Terminal trials](terminal-trials.md) don’t prove what `omp --session-id` does after a tool loses its reply. Rehearse sudden loss during a disposable write. Check for missing or duplicate effects, then verify the disk, session ID, dirty files, metadata denial, private listeners and model access.
- **Capacity.** The $200 monthly budget covers the whole AWS account. The Spot ceiling is not a spending cap. Compare [costs](capacity.md), [regional history](regional-prices.md) and [build pressure](resource-trials.md) before changing capacity. Keep n7 and n8 until the [workflow checks](workflows.md) pass.

**Proposed:** individual developer workspaces and a second execution host. A future Mac mini could take independent assignments and exchange Git revisions, not live processes. See the [OMP delivery proposal](https://github.com/audacioustux/agents/pull/106) for when a queue would help.
