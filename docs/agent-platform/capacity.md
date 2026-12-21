# Capacity worksheet: Mumbai alternatives

**Historical comparison, December 20, 2026.** The [Stockholm host](../../nodes/n9/README.md#before-spending) uses different disks and a different Spot ceiling. Don’t use these estimates as its bill.

[Platform decision](README.md) · Estimates, not a quote or a bill. Reprice before purchase. The [Spot role](../../roles/spot/main.tf) still defaults to a $75 budget, not the owner's new $200 planning limit. Neither alerts nor a relative Spot price filter cap an AWS invoice.

## Compare equal workloads

The [December incident record](../plan-stable-spot.md) reports 24 interruptions in 30 starts on n7 and 23 in 25 on n8 on December 10. Those were fixed pools. The later [unit defaults](../../roles/spot/main.tf) select n7 in Mumbai 1b with 120 GiB and n8 in 1c with 100 GiB and a group, retaining a legacy instance by default. Check actual volumes before counting savings. The older [64 GiB cost example](../../roles/spot/README.md) is not their combined bill.

The [group](../../roles/spot/group.tf) selects eight Graviton vCPUs, 32–64 GiB, current generation, non-burstable, price-capacity-optimized with a 20% relative price filter. [Placement scores](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-placement-score.html) describe capacity at request time, not interruption probability. Neither an older generation in the table nor a larger size necessarily qualifies. Don't widen the filter or assume a second fallback size without checking the eligible pools and adapting guest limits.

Illustration: [regional Linux Spot feed](https://website.spot.ec2.aws.a2z.com/spot.json), ap-south-1, observed 2026-12-20 18:31 UTC, feed timestamp 18:26:39 UTC. The endpoint changes. These are historical inputs, not AZ offers. For a consolidated server assume 730 running hours, 250 GiB persistent plus 16 GiB root at $0.0912/GiB-month, IPv4 at $0.005/hour, and allowances of $5 snapshots, $2 monitoring, $5 transfer and $15 disposable workflow workers. Non-primary subtotal: **$54.91** rounded. The storage and address assumptions approximate the role's local pricing notes; allowances are not measurements.

The 16- and 32-core Spot rows use the 18:26 UTC feed above. The first two rows use [AWS's Mumbai price list](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEC2/current/ap-south-1/index.csv), published 2026-12-19 UTC, shared Linux On-Demand instance hours, SKUs `HE2USSP388KBZKR7` and `9JZJTAWUXRP3D9UG`. The 8-core Spot observation uses the same regional feed at 17:22 UTC. Hold disk size and allowances constant to isolate primary compute. Smaller hosts assume offloading, not equivalent throughput.

| Illustrative host | vCPU / GiB | USD/hour | Modeled month incl. allowances |
|---|---:|---:|---:|
| On-Demand r7g.large | 2 / 16 | 0.0751 | $109.73 |
| On-Demand m6g.xlarge | 4 / 16 | 0.1012 | $128.79 |
| Spot m6g.2xlarge | 8 / 32 | 0.1161 | $139.66 |
| Spot m6g.4xlarge | 16 / 64 | 0.1730 | $181.20 |
| r6g.4xlarge | 16 / 128 | 0.1999 | $200.84 |
| m7g.4xlarge | 16 / 64 | 0.2050 | $204.56 |
| m6g.8xlarge | 32 / 128 | 0.2916 | $267.78 |

Formula: `730 × hourly + 266 × 0.0912 + 730 × 0.005 + 27`. The **zero-tax, no-other-spend upper bound** is about $0.171/hour, not a buying target. For each candidate require `730 × hourly + 54.9092 + other normal AWS charges + tax on that entire normal bill ≤ 180`. If one proportional tax rate `t` applies to everything, the hourly ceiling is `(180 / (1 + t) − 54.9092 − other normal AWS charges) / 730`. Count exceptional fallback tax against the reserve. Every illustrated 16–32 core row misses that target. Earlier lower estimates omitted some allowances. This assumes no old disks: another 220 GiB alone adds $20.06, before any old root volumes. Taxes, fallback, migration overlap and other AWS services must fit the remaining envelope; external model usage is separate. A 744-hour month also changes the calculation. Do not select hardware from this table.

**Overlap check:** retaining 220 GiB for a full month takes the 16-core m6g example to $201.26 and the 4-core On-Demand example to $148.85, **before** old roots, verification hours, address charges for those workers, taxes and other account spend. Add those at actual rates, prorate partial months and avoid double-counting any workload already in the $15 allowance. For planning, count taxes inside $200; propose $180 normal and $20 for exceptional recovery, subject to owner approval. Set a pilot expiry and maximum overlap charge, reconcile the existing $75 alerts with account-wide coverage and reject unfunded overlap.

## J: operator's sizing test

1. Inventory account-wide spend, snapshots, addresses, transfer, alarms, temporary capacity and rollback disks. Measure simultaneous busy time, queue delay, CPU, peak memory, free disk and cache growth across the old workers. Adding their peak core counts ignores idle shutdown. Compare the same completed workload, including rework after interruptions.
2. Quote a small On-Demand agent host plus intermittent verification first, then 8-core Spot (32–64 GiB) and 16-core Spot (64–128 GiB). For burstable hosts include surplus CPU credits. Compare Mumbai with alternatives only after checking gateway latency, data location, access and transfer. Obtain [price history](https://docs.aws.amazon.com/AWSEC2/latest/APIReference/API_DescribeSpotPriceHistory.html) by AZ and eligible type over 30–90 days, weight prices by time including the rate at the window start, and report missing pools. Record placement and actual replacement attempts separately. A single gp3 volume cannot follow a cheaper pool across zones.
3. Compare typical and stressed full-month costs. Substitute fallback hours at the fallback rate; count overlapping hosts separately. Bound fallback duration and extra launches. Alert the owner on forecast overspend, stop discretionary starts and agree what happens at the limit before enabling unattended recovery. Reject a design if the stressed account total exceeds $200 or if recovery misses agreed limits. Avoid long-term purchase commitments while the future office host remains undecided.

Agree on thresholds before a new pilot. An unset limit is not approval.

| Decision | Required thresholds and observations |
|---|---|
| Sizing and ZRAM | Representative days, trials per scenario, simultaneous writers with diagnostics, minimum free memory and disk, maximum p95 tool and queue delay, minimum independently verified results/hour. Compare identical workloads; any OOM fails. |
| Spot versus On-Demand | Maximum interruptions per month, worst recovery time and lost-write age, minimum savings net of rework and fallback. Require zero duplicate external effects. |
| Fallback | Maximum stall duration and recurrence before automation is justified, maximum fallback hours and spend, and operator action at the limit. |

## Measure compression rather than selling more RAM

The [HP configuration](../../nodes/n1/configuration.nix) sets zstd ZRAM at 50% and swappiness 10. [Guest limits](../../roles/guest/compose.yaml) with equal memory and memory-plus-swap allowances can prevent use of host swap. Confirm actual cgroup limits before attributing any benefit. ZRAM is volatile, not a recovery medium.

On a disposable host replay the same fixed concurrency and inputs, cold and warm, with ZRAM off and then bounded to 50%. Include waiting agents, active language servers and a competing build. Record compressed device memory used versus original bytes, swap traffic, memory pressure stalls, OOMs, CPU and p95 tool latency. Keep it only if repeated trials reduce stalls or kills without breaching the same latency and throughput targets. Reserve physical headroom for agents, limit builds first and never count the logical swap size as free RAM. No custom filesystem backend or swap tuning without an observed bottleneck.
