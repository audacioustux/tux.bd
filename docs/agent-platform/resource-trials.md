# What a build adds to a waiting agent

[Platform decision](README.md) · [Host choices and acceptance criteria](capacity.md)

**Keep build concurrency separate from agent count.** In one local run, a waiting OMP process and two language servers occupied 423 MiB together. Starting one Rust build and one TypeScript check raised their combined process-tree footprint to 864 MiB, including the tools. The high point came **after Cargo finished**. Limiting Rust jobs alone would have missed it. This is a small workload, not a per-agent memory allowance.

## Paired jobs, 2026-12-20 UTC

Each row starts both commands together, leaving OMP and both servers running. Times are elapsed from the paired launch to observed exit; all six exits were zero. Each row ran once, in order. Fresh means empty build outputs, not a cold OS page cache.

| State | Cargo build | TypeScript check | Peak combined PSS | Rust target bytes | TS build info bytes |
|---|---:|---:|---:|---:|---:|
| Fresh | 2.304 s | 7.922 s | 864.2 MiB | 17,191,074 | 19,904 |
| No change | 0.043 s | 1.330 s | 582.2 MiB | 17,191,074 | 19,904 |
| One literal changed in each caller | 0.579 s | 1.273 s | 592.0 MiB | 17,366,354 | 19,995 |

- Before launch, the ready sample was OMP 151.4 MiB, tsserver 248.6 MiB and rust-analyzer 23.1 MiB. In 31 fresh samples both build trees were present. Their **whole group** peaked during overlap at 727.4 MiB, including Cargo and descendants at 93.6 MiB and `tsc` at 230.4 MiB. Cargo's own peak was 120.2 MiB at a different instant. At the later group maximum `tsc` alone accounted for 464.1 MiB.
- The harness and children used 18.49 user and 3.87 system CPU seconds in 13.69 wall seconds (GNU time, 163% CPU), including startup and sampling. Once near each paired launch, OMP `get_state` took 2.65 / 3.48 / 3.68 ms and tsserver `quickinfo` took 10.46 / 5.93 / 6.51 ms, respectively. These are local control and open-buffer requests, not model latency, fresh post-edit diagnostics or p95 estimates.
- `du -sb` measured apparent bytes, not allocated blocks or network traffic. The edit added 175,280 Rust target bytes and 91 TS bytes. The unchanged check still loaded the program; `tsc --extendedDiagnostics` reported 6.12 s checking fresh, no check-time line unchanged and 0.05 s checking after the edit. The small difference between warm wall times does not establish that edits are faster.

## Reproduction boundary

Use disposable directories and isolated homes. Copy only published package sources, not a working tree or sessions. The x86-64 Linux laptop had eight logical CPUs and about 11.5 GiB RAM. The trial inherited two CPUs by affinity, nice +10, `RAYON_NUM_THREADS=1`, a 35 s alarm and stop thresholds of 8,020 MiB shared user-slice usage or less than 900 MiB host `MemAvailable`. The shared slice had `memory.high` 8 GiB and `memory.max` 9 GiB. No host settings changed.

1. Start OMP 19.8.6 with `--mode rpc --no-ui --offline --no-tools --no-session --no-skills --no-rules --no-context-files --no-title`. Use a dummy provider key for model selection and send only `get_state`. This measures one responsive, waiting process, not a conversation, tool loop or multiple writers.
2. Open a TypeScript caller importing Zod 4.6.7 from its copied `src/index.js`, defining `z.object({ id: z.number() })` and parsing `{ id: 1 }`. Node 24.22.3 and TypeScript 6.0.3 ran both tsserver (automatic typing acquisition disabled) and `tsc --extendedDiagnostics`. Use that caller as the sole root, ES2022 target, ESNext modules, Bundler resolution, strict, skipLibCheck, noEmit and incremental. Quick info returned the inferred Zod object. The check covered 160 files and 28,918 TypeScript lines.
3. Open an edition-2021 Rust binary calling `memchr::memchr(97, b"abc")` and printing the result, with `memchr` 2.8.4 as a local path dependency. rust-analyzer 2025-10-28 returned the `main` document symbol. **Partial analysis only:** Cargo rejected the server's `--lockfile-path`; metadata fell back to `--no-deps`. Sysroot indexing, build scripts, proc macros and check-on-save were disabled. Do not budget a fully indexed Rust workspace at 23 MiB.
4. Use the existing Rust/Cargo 1.99.1 toolchain directly with a generated offline lockfile, Nix GCC 14.3.0 wrapper on PATH and `cargo build --offline --locked -j1` in the dev profile. Set `RUSTFLAGS=-Clinker-features=-lld` for this fixture because the installed LLD wrapper referenced an absent store path. Run alongside the TS command, repeat unchanged, then change `97` to `98` and the parsed `1` to `2` on disk. Keep outputs between rows, then discard the fixture.

The sampler read `/proc` `smaps_rollup` for each launched tree and its descendants, waiting 40 ms **between** scans. PSS apportions shared pages; sum the same scan, not separate maxima. Scans are not atomic and can miss short peaks (only one unchanged overlap sample). The sampler itself and unrelated jobs are excluded from PSS. Shared slice usage ranged up to 7,938 MiB; minimum host available memory was 1,153 MiB. Neither is attributable solely to the fixture.

## ZRAM and host selection

The host already had a 5.7 GiB logical zstd ZRAM device, lower-priority disk swap and swappiness 10. At both ends ZRAM `mm_stat` showed **4,096 original bytes, 64 compressed bytes, 20,480 allocated bytes**. Host `pswpin` and `pswpout` stayed zero, as did slice swap usage at the endpoints. Slice memory PSI `some` and `full` totals each advanced 1 µs; high, max and OOM event counters stayed zero. **No swap traffic means no evidence of compression benefit.** There was no off/on comparison or deliberate memory pressure.

## Separate controls: active writers and cold pages

Two live OmniRoute Astra writers each read a shared import and created a separate TypeScript function on a tiny disposable base. After both dispatch notices, an unrelated Cargo dev build (`--offline -j1`, fresh target, `regex-syntax` 0.8.11 path dependency) took 4.20 s within the 19.06 s run. Both patches were captured and the combined behavior check passed; the Rust binary parsed its input. This demonstrates overlap, not a measured advantage over offload. It was not the full project or an ARM build.

A separate transient user cgroup isolated synthetic reclaim without changing system swap. Each trial allocated up to 224 one-MiB byte arrays copied from the same Rust sources with distinct first bytes, then sampled each 4 KiB page. With `MemoryMax=384M`, `MemoryHigh=160M` and swap disabled for that group, the 224 MiB run timed out at 25 s (heavy throttling, not an OOM). Allowing 96 MiB of swap finished in 2.67 s. ZRAM's global counters after allocation showed about 73 MiB original and 22 MiB allocated. With `MemoryHigh=320M` and no swap the same sampled checksum took 0.11 s; 128 MiB also fit at the lower threshold without swap. These are single trials, including allocation. This compares swap permission, not two compression algorithms. Repetitive source buffers are unusually compressible. The result supports leaving headroom, not sizing agent heaps by a compression multiplier.

For the [16 GiB On-Demand versus 32–64 GiB Spot comparison](capacity.md), start with one verification pair at a time and measure queue delay before admitting another. Keep warm outputs local when reusable, charge separate targets to disk per checkout, and measure rebuild time after replacement. Reserve physical memory for the OS, active sessions, indexed servers and concurrent tool peaks; credit no ZRAM capacity. Neither host size is qualified by this run. Repeat with representative active writers, full diagnostics and real dependency graphs on the target architecture. Compare verified results/hour, tool and queue p95, disk growth, stalls and OOMs against the same thresholds before choosing local concurrency versus offload.
