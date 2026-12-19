# PBS Verify Tune: Optimize Proxmox Backup Server Verification Performance

[![Proxmox Backup Server](https://img.shields.io/badge/PBS-4.1%2B-blue.svg)](https://www.proxmox.com/en/proxmox-backup-server)
[![Bash](https://img.shields.io/badge/Language-Bash-green.svg)]()
[![License](https://img.shields.io/badge/License-MIT-yellow.svg)]()

**PBS Verify Tune** is an automated bash script designed to solve the problem of **slow Proxmox Backup Server (PBS) verification** and high I/O wait times. If you are struggling with slow backup integrity checks, this tool will benchmark and automatically tune your `read-threads` and `verify-threads` settings for maximum performance on **any storage backend** (HDD, SSD, NVMe, ZFS, Ceph, RAID, etc.).

## The Problem: Slow PBS Verification

When PBS verifies backups, it reads chunks from the storage and calculates SHA-256 hashes. 
* If you have **too few threads**, your storage subsystem will be underutilized.
* If you have **too many threads**, spinning HDDs or saturated storage controllers will suffer from "thrashing" (constant head repositioning or excessive queue depth), causing verification speeds to plummet.

Standard PBS datastore options use default values that might not be optimal for your specific hardware.

## The Solution: Automated Tuning

This script finds the "sweet spot" for your hardware by running adaptive benchmarks:
1. **Finds optimal `read-threads` (Readers):** Determines the exact number of threads your storage backend can handle before I/O thrashing occurs.
2. **Finds optimal `verify-threads` (Workers):** Determines the optimal number of CPU threads to calculate hashes without bottlenecking the storage.

### Key Features & Methodology
* **Developer-Approved Methodology:** Proxmox developers themselves benchmark verification with the page cache dropped — the tests behind the verify thread options used `echo 3 > /proc/sys/vm/drop_caches && time proxmox-backup-manager verify <datastore> --read-threads X --verify-threads Y --ignore-verified false` ([Christian Ebner, pbs-devel, 2025-11-14](https://lore.proxmox.com/pbs-devel/5a731352-1f77-4b15-9a22-7064b70ce519@proxmox.com)). This script automates exactly that approach: the read-threads × verify-threads matrix from those benchmark tables is what the script's two phases reproduce.
* **Cache-Controlled Benchmarking (`CACHE_MODE`):** In `cold` mode the script clears the Linux page cache (`/proc/sys/vm/drop_caches`) before every run to measure raw disk reads. In `warm` mode caches are kept intact, which reveals the **theoretical maximum** speed (CPU/RAM-bound instead of disk-bound). `both` measures both and reports each. ⚠️ Note: on **ZFS** datastores `drop_caches` does not flush the ZFS ARC, and on **S3/remote** backends there is no local page cache at all — for those backends use `warm`/`both` and interpret cold numbers accordingly. The same applies when PBS runs in a **VM** (datastore via `virtiofs`/`9p`) or on a **network filesystem** (NFS/CIFS/SMB): the guest-side `drop_caches` cannot clear the host's cache (e.g. the Proxmox host's ZFS ARC), so "cold" runs may still be served from host RAM. The preflight detects these setups and warns about them.
* **Whole-Snapshot Aggregation:** Speed is aggregated over *all* index/archive log lines of the snapshot (total MiB ÷ total seconds), not just the last archive, and both read and decode speeds are reported.
* **Robust Statistics:** Uses **Median (P50)** for Speed and Time to prevent random disk spikes from skewing results. It also reports the Maximum Time across the counted runs.
* **Tolerance-Gated Plateau Detection:** Each new run is compared against the current accepted best speed. A step counts as progress only when it beats the best by more than the **result tolerance** (`--tolerance`, default 5%); gains at or below the tolerance — including zero — are drops toward the plateau stop, so small fluctuations never shift the accepted best. In `both` mode the scan stops only when **all** measured curves have plateaued; a plateaued curve is not re-measured in later steps. Failed runs are excluded from the statistics instead of being counted as "zero".
* **Informational Decode Saturation Scan (opt-in, `--decode-scan`):** A read plateau does not mean decode throughput stopped growing. When the scan is enabled and the warm read curve plateaus, the script continues the warm workers series and tracks the raw decode peak, then reports where decode saturates as a separate `[i]`-style informational block (`decode: … MiB/s peak, stops growing at workers=N`; a `read: … MiB/s peak at workers=N` line is added when the continuation finds a new raw read peak past the plateau) and adds a `decode saturation` row to the FINAL RECOMMENDATION table (the workers value where the decode curve stops growing) with an informational `[i]` footnote (white bold marker, plain text). It never affects the read recommendation.
* **Two-Phase Benchmarking:** Storage I/O (Readers) then CPU (Workers).
* **Beautiful CLI:** Color-coded output with a ready-to-copy command for PBS.

## Prerequisites & Installation

* **Proxmox Backup Server 4.1** or newer.
* `jq`, `sysstat` (`iostat`), and `util-linux`.
* **Root access on the PBS server host** (required to drop RAM caches; also enables automatic local API authentication — no credentials needed).

```bash
# 1. Install dependencies
apt update && apt install -y sysstat jq util-linux

# 2. Clone the repository
git clone https://github.com/yoursoulmycare/pbs-verify-tune.git
cd pbs-verify-tune

# 3. Make executable
chmod +x pbs-verify-tune.sh
```

## Configuration

All parameters are passed as **GNU-style command-line options** — run `./pbs-verify-tune.sh --help` for the full list:

```bash
./pbs-verify-tune.sh \
  --datastore backup_vm \
  --snapshot vm/105/2026-11-29T00:30:22Z \
  --cache-mode both \
  --probe-oversubscription
```

| Option | Config key | Description |
|---|---|---|
| `--datastore NAME` | `DATASTORE` | PBS datastore name (**required**) |
| `--snapshot ID` | `SNAPSHOT_ID` | Test snapshot `<type>/<id>/<time>` (**required**) |
| `--namespace NS` | `NAMESPACE` | Backup namespace |
| `--runs N` | `RUNS_PER_STEP` | Runs per thread count (default 5) |
| `--max-readers N` | `MAX_READERS` | Highest reader count to test, 1–32 (default 32) |
| `--cache-mode MODE` | `CACHE_MODE` | `cold` (default), `warm`, or `both` — see Methodology above |
| `--recommend-mode MODE` | `RECOMMEND_MODE` | In `both` mode: which curve is the primary recommendation — `cold` (default) or `warm` (see below) |
| `--tolerance PCT` | `TOLERANCE_PCT` | Result tolerance, 0–50 (default 5): a step counts as progress only if it beats the current best by more (see below) |
| `--decode-scan` | `DECODE_SCAN` | Run the informational decode saturation scan after the warm workers plateau (default: off; see below) |
| `--timeout SECONDS` | `TASK_TIMEOUT` | Safety timeout per verify run (default 7200) |
| `--probe-oversubscription` | `PROBE_OVERSUBSCRIPTION` | Measure the overhead beyond the found plateau |

The config file `pbs-verify-tune.conf` is **optional** (kept for backward compatibility): if present, it is read first, and command-line options override it. When required values are missing and a terminal is available, the script asks for them interactively.

**Choosing the recommendation driver (`--recommend-mode`).** This option is only meaningful when both curves are measured (`--cache-mode both`) — it decides which of the two the recommendation follows. In a single-cache mode it is ignored: `cold` mode always recommends on the cold curve, `warm` mode always on the warm curve.

| `--cache-mode` | `--recommend-mode` | What is measured | Primary recommendation |
|---|---|---|---|
| `cold` | any | cold only | cold |
| `warm` | any | warm only | warm |
| `both` | `cold` (default) | cold + warm | cold |
| `both` | `warm` | cold + warm | warm |

- `cold` — the disk-bound optimum: the smallest thread configuration reaching 98% of the cold peak. Conservative, ignores cache effects.
- `warm` — the cache-resident optimum: the smallest thread configuration reaching 98% of the peak warm speed (maximum speed at the minimal thread count). On a disk-bound datastore this never hurts cold throughput (the disk is the bottleneck either way), and it is the right choice when snapshots are verified repeatedly or live in cache — thread counts then scale with the CPU, up to the logical core count. The reader-scan baseline and the worker fallback also use the logical core count.

> **Tip:** if all you want is the warm optimum, run `--cache-mode warm` directly — it measures only the warm curve and produces the very same recommendation, without the extra cold runs. `--recommend-mode warm` is only needed when you also want the cold curve measured alongside it (`--cache-mode both`, for diagnostics: cold floor + warm ceiling). On disk-bound datastores `both` is considerably slower than `warm` alone, because every thread configuration is verified twice and the cold runs dominate the runtime.

**Per-curve workers scan (`both` mode).** Each curve usually peaks at a different reader count, so every workers scan in `both` mode measures a single curve: the primary scan runs at the primary readers (only the primary curve measured — no redundant runs of the secondary curve at the wrong baseline), then the secondary curve gets its own scan at its own recommended readers. Every recommended (readers, workers) pair is therefore internally consistent — a workers value is never borrowed from another curve's baseline.

**Result tolerance (`--tolerance`).** Every benchmark step is evaluated against the accepted best speed of each curve. It counts as **progress** only if it beats the best by **more than** the tolerance (`gain > T`); gains at or below the tolerance — including zero — are **drops** counted toward the plateau stop (3 consecutive drops end the phase). The tolerance gates the drops, the plateau counters and the "VS gated-best" display; the recommendation rule (98% of the peak) is computed from the **raw observed peak**, so a gain inside the tolerance band still raises the peak the 98% threshold is computed from. Each phase summary shows the measured speed **at the recommended value** and a footnote naming each curve's raw peak (`[i] smallest number of threads reaching 98% of the curve peak`). Higher values stop the scan earlier (only significant improvements continue it); `0` counts every strictly positive gain as progress. Range: 0–50 percent, default: 5. Fractional values are allowed (e.g. `--tolerance 5.5` or `TOLERANCE_PCT=5.5`).

### 🔐 Authentication — nothing to configure

The script runs **as root directly on the PBS server host** and talks to the local API through `proxmox-backup-debug`. In this mode authentication is fully automatic: the tool signs a `root@pam` ticket with the local keyring and picks up the server certificate fingerprint by itself (`connect_to_localhost()` in the [PBS source](https://git.proxmox.com/?p=proxmox-backup.git;a=tree;f=src/client_helpers.rs)). **No password, API token, or fingerprint configuration is needed** — run the script on the PBS host as root and it just works. No secrets are ever stored on disk.

## Usage

```bash
# Full run with explicit options (as root)
./pbs-verify-tune.sh --datastore backup_vm --snapshot vm/105/2026-11-29T00:30:22Z

# Guided mode: missing required values are requested interactively
./pbs-verify-tune.sh

# Validate everything without running tests (preflight: dependencies,
# PBS version >= 4.1, datastore, snapshot, running tasks)
./pbs-verify-tune.sh --check-only
```

If you interrupt the script (Ctrl-C), the currently running verify task is stopped automatically.

Before testing, the preflight verifies that the datastore and the snapshot actually exist. If the snapshot time is wrong, the script stops and lists the available snapshots — PBS would otherwise end verify tasks for missing snapshots as "successful", but with no data at all.

At the end of the test, the script will output a ready-to-use command like this:
```bash
proxmox-backup-manager datastore update <datastore> --tuning default-verification-readers=X,default-verification-workers=Y
```

> **Note:** `datastore update --tuning` **replaces the entire** tuning string. If the script finds existing tuning options on the datastore, the command it prints already merges them with the new `default-verification-readers`/`default-verification-workers` values, so your other options are preserved.

## Official PBS References

* PBS 4.1 added verify job parallelism control (`--read-threads` / `--verify-threads` per job, and the datastore tuning keys `default-verification-readers` / `default-verification-workers`):
  * [PBS release history / roadmap](https://pbs.proxmox.com/wiki/Roadmap)
  * [pbs-devel patch series by Nicolas Frey](https://lore.proxmox.com/pbs-devel/20251124110427.194887-1-n.frey@proxmox.com)
  * [Developer benchmark methodology — dropping caches before verify tests (Christian Ebner, pbs-devel)](https://lore.proxmox.com/pbs-devel/5a731352-1f77-4b15-9a22-7064b70ce519@proxmox.com)
* [PBS docs: Verification (Maintenance Tasks)](https://pbs.proxmox.com/docs/maintenance.html)
* [PBS docs: Datastore configuration and tuning options](https://pbs.proxmox.com/docs/storage.html)
* PBS source code: [git.proxmox.com/proxmox-backup](https://git.proxmox.com/?p=proxmox-backup.git)

## License
MIT License. See `LICENSE` for details.
