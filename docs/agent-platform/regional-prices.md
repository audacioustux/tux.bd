# Which region deserves a pilot?

**Screen, 2026-12-20 UTC. No launch or purchase.** Prefer ARM64 for compatibility with the current Linux worker images. Investigate Hyderabad first, Stockholm second. Do not select either from the cheapest price. The [capacity worksheet](capacity.md) remains the Mumbai baseline, not a deployment choice.

## What the rates mean

The [AWS Linux Spot feed](https://website.spot.ec2.aws.a2z.com/spot.json) timestamped 19:26:37 UTC listed eight M/R Graviton 6–9 `4xlarge` types (including local-disk variants) below $0.139/hour in Hyderabad, ten in Stockholm and one in Malaysia. None met that screen in Mumbai, Singapore, Tokyo, Frankfurt, Ireland, Virginia, Ohio or Oregon. This is a rough 15% tax, $180 normal-spend screen before existing account charges. A regional entry is not an available pool in any particular zone. Current worker filters also exclude some generations and all 16-core sizes.

[Hyderabad](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEC2/current/ap-south-2/index.csv) and [Stockholm](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEC2/current/eu-north-1/index.csv) AWS price lists published December 19 give gp3 rates of $0.0912 and $0.0836 per GB-month respectively. Use `730 × (hourly + 0.005 IPv4) + 266 × gp3 + 27` before tax. The $27 includes $15 of isolated work, not unlimited verifier hours. Apply 15% to that subtotal for the sensitivity below. [AWS Bangladesh guidance](https://aws.amazon.com/tax-help/bangladesh/) distinguishes nonregistered customers from qualifying registered businesses with updated tax settings. Check the actual seller, payer and linked accounts; a self-assessment obligation may remain. Region alone does not determine tax.

| Hyderabad Linux | vCPU / GiB | USD/hour | Modeled month incl. 15% | Plus 220 GiB retained in Mumbai, incl. 15% |
|---|---:|---:|---:|---:|
| Spot m6g.4xlarge | 16 / 64 | 0.0417 | $98.15 | $121.23 |
| Spot r6g.4xlarge | 16 / 128 | 0.0535 | $108.06 | $131.13 |
| Spot m6g.8xlarge | 32 / 128 | 0.0901 | $138.78 | $161.86 |
| Spot m6a.4xlarge (AMD) | 16 / 64 | 0.0781 | $128.71 | $151.78 |
| On-Demand m6g.xlarge | 4 / 16 | 0.1012 | $148.10 | $171.18 |

The Spot rows hold a **single observation** constant for an entire month. Do not extrapolate availability, especially for 32 cores. A 744-hour month with 400 GiB persistent instead of 250 and the retained disks already brings that 32-core example to $179.12 before additional charges. A whole month of Hyderabad On-Demand m6g.4xlarge at $0.4048/hour costs $295.50 for compute alone. An automatic same-size fallback is not a budget plan.

## Historical cross-check

[DoiT history API](https://www.doit.com/compute/docs/api), `GET /api/v1/spot/instances/{region}/{type}/history?range=30d` or `90d`. End sample 2026-12-20 18:00 UTC. Each populated AZ series had 360 or 1,080 samples at two-hour intervals. Arithmetic means therefore weight each observation equally in time. Ranges below are across three fixed physical zone IDs per region, **not** switching zones every two hours. USD/hour rounded to four decimals. Sampled prices can miss brief changes. Neither Hyderabad nor Malaysia returned usable 30-day series for the compared types; Hyderabad also lacked the three 90-day series requested. Missing is not zero.

| Type | Mumbai 30-day mean range | Stockholm 30-day mean range | Stockholm 90-day mean range |
|---|---:|---:|---:|
| m6g.2xlarge (8 ARM) | 0.1113–0.1395 | 0.0713–0.0742 | not requested |
| m6g.4xlarge (16 ARM) | 0.1830–0.2015 | 0.1238–0.1446 | 0.0993–0.1090 |
| r6g.4xlarge (16 ARM) | 0.2325–0.2823 | 0.0856–0.1066 | 0.0856–0.1152 |
| m6g.8xlarge (32 ARM) | 0.2872–0.4739 | 0.1435–0.2018 | 0.1433–0.1809 |
| m6i.4xlarge (16 Intel vCPU) | 0.3139–0.3241 | 0.1404–0.1571 | not requested |

The same 90-day query for Mumbai returned `m6g.4xlarge` means of $0.1950, $0.1960 and $0.2340/hour in `aps1-az1`, `aps1-az2` and `aps1-az3`, respectively. The earlier Mumbai worksheet uses two explicitly dated feed observations, not the historical series here.

Stockholm r6g.4xlarge at the displayed 90-day means models $132.68–157.53 including 15%, before overlap. The cheapest series was flat even across 90 days: verify freshness against AWS before relying on it. At the highest zone's sampled 90-day p95 ($0.1594/h), holding that price a month with old disks would cost $217.71. This stress scenario is not a percentile of monthly bills. Even Mumbai's cheapest 90-day m6g.4xlarge mean ($0.1950/h) models $226.85 before overlap.

## What blocks a purchase

The available AWS SSO sessions had expired. No account bill, tax status, opt-in region status, quota, AZ offering or placement score was verified. The retrieved [advisor dataset](https://spot-bid-advisor.s3.amazonaws.com/spot-advisor-data.json) was dated March 20; reject it as a current estimate. [Interruption bands](https://aws.amazon.com/ec2/spot/instance-advisor/) are historical aggregates, not minutes of downtime. Neither a low price nor an unchanged price establishes a low interruption rate.

With authorized read access, check AZ-specific AWS history against the samples, eligible ARM types in the **same** zone, current placement, spend to date, outstanding commitments and launch quotas. Check actual SSH and gateway latency, transfer and permitted data locations before moving code. Compare the same Rust and TypeScript workload on both architectures before treating an x86 vCPU as equivalent. Use separate compatible images and cache keys. Run the [recovery and cost gates](README.md) before migration. Keep the existing workers until the replacement proves itself; a failed screen must not turn into a permanent second bill.
