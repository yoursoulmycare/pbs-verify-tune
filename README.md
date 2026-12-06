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

### Key Features
* **Universal Compatibility:** Works with any storage backend (ZFS, LVM, RAID, single disks, etc.).
* **Two-Phase Benchmarking:** Storage I/O (Readers) then CPU (Workers).
* **Smart Averaging:** Runs each test multiple times (configurable) to smooth out I/O fluctuations.
* **Plateau Detection:** Stops automatically after 3 consecutive performance drops, saving you time.
* **Auto CPU Detection:** Automatically detects physical and logical cores to prevent CPU bottlenecking.
* **Beautiful CLI:** Color-coded output with a ready-to-copy command for PBS.

## Prerequisites & Installation

* **Proxmox Backup Server 4.1** or newer (uses `proxmox-backup-debug`).
* `jq`, `sysstat` (`iostat`), and `util-linux`.

```bash
# 1. Install dependencies
apt update && apt install -y sysstat jq util-linux

# 2. Clone the repository
git clone https://github.com/yourusername/pbs-verify-tune.git
cd pbs-verify-tune

# 3. Make executable
chmod +x pbs-verify-tune.sh
```

## Configuration

1. Copy the example config:
   ```bash
   cp pbs-verify-tune.conf.example pbs-verify-tune.conf
   ```
2. Edit `pbs-verify-tune.conf`. You must specify:
   * `DATASTORE`: The name of your PBS datastore.
   * `SNAPSHOT_ID`: A test snapshot to verify (e.g., `vm/105/2026-11-29T00:30:22Z`).
   * `PBS_PASSWORD`: **This field is mandatory.** Because the script runs tests in the background to generate spinners and metrics, it cannot handle interactive password prompts. You must provide your API Token Secret or standard user password here.

**Authentication Note:** It is highly recommended to use an **API Token** (with `Datastore.Audit` and `Datastore.Verify` privileges) instead of a root password.

## Usage

1. **Validate configuration:**
   ```bash
   ./pbs-verify-tune.sh --check-only
   ```
2. **Run the benchmark:**
   ```bash
   ./pbs-verify-tune.sh
   ```

*(Note: Total execution time depends on your snapshot size and the `RUNS_PER_STEP` accuracy setting, as the script runs multiple verification cycles).*

At the end of the test, the script will output a ready-to-use command like this:
```bash
proxmox-backup-manager datastore update <datastore> --tuning default-verification-readers=X,default-verification-workers=Y
```

## License
MIT License. See `LICENSE` for details.