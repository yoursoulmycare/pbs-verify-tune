#!/usr/bin/env bash
# ==============================================================================
# pbs-verify-tune.sh
# Tune verification threads for Proxmox Backup Server (PBS).
#
# This script automates the process of finding the optimal number of read
# and verify threads for your specific hardware by running adaptive tests.
# Uses Median (P50) for robust performance evaluation.
# Compares new results against the absolute peak to accurately detect plateaus.
#
# Requires PBS 4.1+ (verify job thread options: --read-threads / --verify-threads
# and the datastore tuning keys default-verification-readers / -workers).
#
# Configuration: GNU-style command-line options (see --help), interactive
# prompts for missing values, or an optional pbs-verify-tune.conf
# (precedence: defaults < config file < command line < prompts).
#
# Authentication: run as root on the PBS host — proxmox-backup-debug then
# signs a root@pam ticket with the local keyring automatically; no password,
# token or fingerprint configuration is required.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/pbs-verify-tune.conf"
OUTPUT_DIR="/tmp/pbs-verify-tune"
THRESHOLD_PCT=98
PBS_MIN_VERSION="4.1"
VERSION="2.0.0"
MAX_THREADS=32              # PBS hard limit for read/verify threads (1..32)

# Global variables to store final recommendations
REC_READERS="0"
REC_WORKERS="0"

# Runtime state (used by the cleanup trap on interrupt)
CURRENT_UPID=""
IOSTAT_PID=""
WAIT_EXIT_STATUS=""
CHECK_ONLY=0
PROBE_OVERSUBSCRIPTION=0
PRIMARY_MODE="cold"         # cache mode whose results drive the recommendation
RECOMMEND_MODE="cold"       # cold|warm: which curve drives the recommendation (both mode)

# ============================================================
# HELPERS
# ============================================================
log()     { echo -e "\033[1;32m[+]\033[0m $*"; }
warn()    { echo -e "\033[1;33m[!]\033[0m $*"; }
err()     { echo -e "\033[1;31m[x]\033[0m $*" >&2; }
hdr()     { echo -e "\n\033[1;35m[---]\033[0m \033[1;37m$*\033[0m"; }
sub_hdr() { echo -e "\n\033[1;34m[--]\033[0m \033[1;36m$*\033[0m"; }

usage() {
    cat <<EOF
pbs-verify-tune ${VERSION} — automated thread tuning for PBS verify jobs (PBS 4.1+)

Usage: $(basename "$0") [OPTION]...

Required parameters (command line > config file > interactive prompt):
      --datastore NAME        PBS datastore name
      --snapshot ID           Snapshot to test, format <type>/<id>/<time>
                              (e.g. vm/105/2026-11-29T00:30:22Z)

Benchmark options:
      --namespace NS          Backup namespace (default: none)
      --runs N                Runs per thread count (default: 5)
      --max-readers N         Highest reader count to test, 1-32 (default: 32)
      --cache-mode MODE       cold | warm | both (default: cold)
      --timeout SECONDS       Safety timeout per verify run (default: 7200)
      --recommend-mode MODE   cold | warm: which benchmark curve drives the
                              recommendation in 'both' mode (default: cold;
                              warm recommends the minimal thread count reaching
                              the peak cache-resident speed)
      --probe-oversubscription
                              Also measure the overhead beyond the found plateau

Other options:
      --check-only            Validate dependencies and PBS connectivity, run no tests
      --version               Print version and exit
  -h, --help                  Print this help and exit

Values can also be set in pbs-verify-tune.conf (optional); command-line
options take precedence. Missing required values are requested
interactively when a terminal is available.

Examples:
  $(basename "$0") --datastore backup --snapshot vm/105/2026-11-29T00:30:22Z
  $(basename "$0") --datastore backup --snapshot vm/105/2026-11-29T00:30:22Z \\
      --cache-mode both --probe-oversubscription
  $(basename "$0") --check-only
EOF
    exit 0
}

get_logical_cores() {
    nproc
}

# Clamp a thread count to the PBS-accepted range (1..MAX_THREADS).
clamp_threads() {
    local v=$1
    if ! [[ "$v" =~ ^[0-9]+$ ]]; then echo 1; return; fi
    if [ "$v" -lt 1 ]; then v=1; fi
    if [ "$v" -gt "$MAX_THREADS" ]; then v=$MAX_THREADS; fi
    echo "$v"
}

# Stop a running PBS task (best effort, used by the cleanup trap and on timeout).
stop_task() {
    local upid=$1
    proxmox-backup-manager task stop "$upid" >/dev/null 2>&1 ||
        proxmox-backup-debug api delete "/nodes/localhost/tasks/${upid}" >/dev/null 2>&1 ||
        true
}

# Kill the background iostat of the current run, if any.
stop_iostat() {
    if [ -n "${IOSTAT_PID:-}" ]; then
        kill "$IOSTAT_PID" 2>/dev/null || true
        wait "$IOSTAT_PID" 2>/dev/null || true
        IOSTAT_PID=""
    fi
}

# Kill leftover iostat and stop the running verify task on interrupt/exit.
cleanup() {
    local rc=$?
    trap - INT TERM EXIT HUP
    stop_iostat
    if [ -n "${CURRENT_UPID:-}" ]; then
        echo
        warn "Interrupted — stopping running verify task ${CURRENT_UPID}"
        stop_task "$CURRENT_UPID"
        CURRENT_UPID=""
    fi
    exit "$rc"
}
trap cleanup INT TERM EXIT HUP

# ============================================================
# ARGUMENTS (GNU-style: --opt value and --opt=value)
# ============================================================
need_value() {
    if [ $# -lt 2 ] || [ -z "${2:-}" ] || [[ "${2:-}" == -* ]]; then
        err "option $1 requires a value"
        exit 1
    fi
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --datastore=*)   DATASTORE="${1#*=}" ;;
            --datastore)     need_value "$@"; DATASTORE="$2"; shift ;;
            --snapshot=*)    SNAPSHOT_ID="${1#*=}" ;;
            --snapshot)      need_value "$@"; SNAPSHOT_ID="$2"; shift ;;
            --namespace=*)   NAMESPACE="${1#*=}" ;;
            --namespace)     need_value "$@"; NAMESPACE="$2"; shift ;;
            --runs=*)        RUNS_PER_STEP="${1#*=}" ;;
            --runs)          need_value "$@"; RUNS_PER_STEP="$2"; shift ;;
            --max-readers=*) MAX_READERS="${1#*=}" ;;
            --max-readers)   need_value "$@"; MAX_READERS="$2"; shift ;;
            --cache-mode=*)  CACHE_MODE="${1#*=}" ;;
            --cache-mode)    need_value "$@"; CACHE_MODE="$2"; shift ;;
            --timeout=*)     TASK_TIMEOUT="${1#*=}" ;;
            --timeout)       need_value "$@"; TASK_TIMEOUT="$2"; shift ;;
            --recommend-mode=*) RECOMMEND_MODE="${1#*=}" ;;
            --recommend-mode)   need_value "$@"; RECOMMEND_MODE="$2"; shift ;;
            --probe-oversubscription) PROBE_OVERSUBSCRIPTION=1 ;;
            --check-only)    CHECK_ONLY=1 ;;
            --version)       echo "pbs-verify-tune ${VERSION}"; exit 0 ;;
            -h|--help)       usage ;;
            *) err "unknown option: $1 (try --help)"; exit 1 ;;
        esac
        shift
    done
}

# ============================================================
# CONFIGURATION (defaults < config file < command line < prompts)
# ============================================================
set_defaults() {
    DATASTORE="${DATASTORE:-}"
    SNAPSHOT_ID="${SNAPSHOT_ID:-}"
    NAMESPACE="${NAMESPACE:-}"
    RUNS_PER_STEP="${RUNS_PER_STEP:-5}"
    MAX_READERS="${MAX_READERS:-32}"
    CACHE_MODE="${CACHE_MODE:-cold}"
    TASK_TIMEOUT="${TASK_TIMEOUT:-7200}"
    RECOMMEND_MODE="${RECOMMEND_MODE:-cold}"
    PROBE_OVERSUBSCRIPTION="${PROBE_OVERSUBSCRIPTION:-0}"
}

load_config_file() {
    # The config file is optional — everything can be set via CLI or prompts.
    if [ -f "$CONFIG_FILE" ]; then
        log "using config file: $CONFIG_FILE"
        # shellcheck source=pbs-verify-tune.conf
        source "$CONFIG_FILE"
    fi
    mkdir -p "$OUTPUT_DIR"
    rm -f "${OUTPUT_DIR}"/*_speed
}

# Ask for missing required values (interactive mode, terminal only).
prompt_missing() {
    if [ -z "$DATASTORE" ] && [ -t 0 ]; then
        read -rp "PBS datastore name: " DATASTORE
    fi
    if [ -z "$SNAPSHOT_ID" ] && [ -t 0 ]; then
        echo "Snapshot ID format: <type>/<id>/<time>  (e.g. vm/105/2026-11-29T00:30:22Z)"
        read -rp "Snapshot ID to benchmark: " SNAPSHOT_ID
    fi
}

validate_config() {
    if ! [[ "$RUNS_PER_STEP" =~ ^[0-9]+$ ]] || [ "$RUNS_PER_STEP" -lt 1 ]; then
        warn "RUNS_PER_STEP='${RUNS_PER_STEP}' is invalid — using 5"
        RUNS_PER_STEP=5
    fi
    if ! [[ "$MAX_READERS" =~ ^[0-9]+$ ]] || [ "$MAX_READERS" -lt 1 ]; then
        warn "MAX_READERS='${MAX_READERS}' is invalid — using ${MAX_THREADS}"
        MAX_READERS=$MAX_THREADS
    fi
    if [ "$MAX_READERS" -gt "$MAX_THREADS" ]; then
        warn "MAX_READERS=${MAX_READERS} exceeds the PBS thread limit — clamping to ${MAX_THREADS}"
        MAX_READERS=$MAX_THREADS
    fi
    case "$CACHE_MODE" in
        cold|warm|both) ;;
        *)
            warn "CACHE_MODE='${CACHE_MODE}' is invalid (use cold|warm|both) — using 'cold'"
            CACHE_MODE="cold"
            ;;
    esac
    if ! [[ "$TASK_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$TASK_TIMEOUT" -lt 60 ]; then
        warn "TASK_TIMEOUT='${TASK_TIMEOUT}' is invalid — using 7200"
        TASK_TIMEOUT=7200
    fi
    case "$PROBE_OVERSUBSCRIPTION" in
        true|yes|on)  PROBE_OVERSUBSCRIPTION=1 ;;
        false|no|off) PROBE_OVERSUBSCRIPTION=0 ;;
        0|1) ;;
        *)
            warn "PROBE_OVERSUBSCRIPTION='${PROBE_OVERSUBSCRIPTION}' is invalid — using 0"
            PROBE_OVERSUBSCRIPTION=0
            ;;
    esac

    # Which curve drives the recommendation:
    #  - CACHE_MODE=warm            → warm (the only curve measured)
    #  - RECOMMEND_MODE=warm + both → warm: recommends the minimal thread count
    #    reaching the peak cache-resident speed; on a disk-bound datastore this
    #    never hurts cold throughput
    #  - otherwise                  → cold (the disk-bound optimum)
    case "$RECOMMEND_MODE" in
        cold|warm) ;;
        *)
            warn "RECOMMEND_MODE='${RECOMMEND_MODE}' is invalid (use cold|warm) — using 'cold'"
            RECOMMEND_MODE="cold"
            ;;
    esac
    if [ "$CACHE_MODE" = "warm" ]; then
        PRIMARY_MODE="warm"
    elif [ "$RECOMMEND_MODE" = "warm" ]; then
        if [ "$CACHE_MODE" = "cold" ]; then
            warn "RECOMMEND_MODE='warm' ignored — cache mode 'cold' produces no warm data (use --cache-mode both or warm)"
            PRIMARY_MODE="cold"
        else
            PRIMARY_MODE="warm"
        fi
    else
        PRIMARY_MODE="cold"
    fi
}

print_settings() {
    sub_hdr "Effective settings"
    echo -e " Datastore:              \033[1;36m${DATASTORE}\033[0m"
    echo -e " Snapshot:               \033[1;36m${SNAPSHOT_ID}\033[0m"
    if [ -n "${NAMESPACE:-}" ]; then
        echo -e " Namespace:              ${NAMESPACE}"
    fi
    echo -e " Cache mode:             \033[1;36m${CACHE_MODE}\033[0m (recommendation based on ${PRIMARY_MODE})"
    echo -e " Runs per step:          ${RUNS_PER_STEP}"
    echo -e " Max readers:            ${MAX_READERS}"
    echo -e " Run timeout:            ${TASK_TIMEOUT}s"
    if [ "$PROBE_OVERSUBSCRIPTION" -eq 1 ]; then
        echo -e " Oversubscription probe: \033[1;32menabled\033[0m"
    else
        echo -e " Oversubscription probe: disabled"
    fi
}

# ============================================================
# CHECKS (local dependencies & config)
# ============================================================
check_all() {
    local ok=1
    [ "$EUID" -eq 0 ] || { err "must run as root (required for dropping caches)"; ok=0; }

    local missing=()
    for c in proxmox-backup-manager proxmox-backup-debug iostat jq; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        err "missing commands: ${missing[*]}"
        echo "  Install with: apt update && apt install -y sysstat jq"
        ok=0
    fi

    [ -n "${DATASTORE:-}" ]   || { err "DATASTORE is empty — set --datastore NAME or fill in the config file";   ok=0; }
    [ -n "${SNAPSHOT_ID:-}" ] || { err "SNAPSHOT_ID is empty — set --snapshot <type>/<id>/<time> or fill in the config file"; ok=0; }

    if [ -n "${SNAPSHOT_ID:-}" ] && ! [[ "$SNAPSHOT_ID" =~ ^[^/]+/[^/]+/.+ ]]; then
        err "SNAPSHOT_ID '${SNAPSHOT_ID}' has an invalid format — expected <type>/<id>/<time> (e.g. vm/105/2026-11-29T00:30:22Z)"
        ok=0
    fi

    if [ "$ok" -eq 0 ]; then echo >&2; err "checks failed"; return 1; fi
    log "all local checks passed. Runs per step: $RUNS_PER_STEP, cache mode: $CACHE_MODE"
}

# ============================================================
# PREFLIGHT (PBS API: version, datastore, snapshot, tasks)
# ============================================================
api_preflight() {
    # --- PBS version (verify thread tuning requires 4.1+) ---
    local ver major minor
    ver=$(proxmox-backup-debug api get /version --output-format json 2>/dev/null | jq -r '.version // empty' 2>/dev/null || true)
    if [ -z "$ver" ]; then
        warn "could not read PBS version from the API — skipping version check"
    elif [[ "$ver" =~ ^([0-9]+)\.([0-9]+) ]]; then
        major="${BASH_REMATCH[1]}"
        minor="${BASH_REMATCH[2]}"
        if [ "$major" -gt 4 ] || { [ "$major" -eq 4 ] && [ "$minor" -ge 1 ]; }; then
            log "PBS version $ver — OK (thread tuning requires ${PBS_MIN_VERSION}+)"
        else
            err "PBS version $ver is too old: verify thread tuning requires ${PBS_MIN_VERSION}+"
            err "Upgrade PBS first (proxmox-backup-server package from the PBS repository)."
            return 1
        fi
    else
        warn "unrecognized version string '$ver' — skipping version check"
    fi

    # --- datastore exists ---
    if ! proxmox-backup-debug api get "/config/datastore/${DATASTORE}" --output-format json >/dev/null 2>&1; then
        err "datastore '${DATASTORE}' not found in the PBS configuration"
        return 1
    fi
    log "datastore '${DATASTORE}' exists"

    # --- snapshot exists ---
    local stype rest sid stime
    stype="${SNAPSHOT_ID%%/*}"
    rest="${SNAPSHOT_ID#*/}"
    sid="${rest%%/*}"
    stime="${rest#*/}"

    local ns_arg=()
    if [ -n "${NAMESPACE:-}" ]; then ns_arg=(--ns "$NAMESPACE"); fi

    local snaps
    snaps=$(proxmox-backup-debug api get "/admin/datastore/${DATASTORE}/snapshots" \
        --backup-type "$stype" --backup-id "$sid" "${ns_arg[@]}" \
        --output-format json 2>/dev/null || true)

    if [ -z "$snaps" ] || [ "$snaps" = "null" ] || [ "$snaps" = "[]" ] || [ "$snaps" = "{}" ] \
        || [ "$snaps" = '{"data":[]}' ] || [ "$snaps" = '{"data":null}' ]; then
        err "backup group '${stype}/${sid}' not found in datastore '${DATASTORE}'${NAMESPACE:+ (namespace '${NAMESPACE}' — check --namespace)}"
        # Best effort: list the groups that do exist so the user can fix the ID.
        local groups
        groups=$(proxmox-backup-debug api get "/admin/datastore/${DATASTORE}/snapshots" \
            "${ns_arg[@]}" --output-format json 2>/dev/null \
            | jq -r '.. | objects | select(has("backup-type") and has("backup-id")) | "\(.["backup-type"])/\(.["backup-id"])"' 2>/dev/null \
            | sort -u | head -n 10 || true)
        if [ -n "$groups" ]; then
            err "groups available in this datastore:"
            printf '%s\n' "$groups" | sed 's/^/      /'
        fi
        return 1
    fi

    # Snapshot timestamps (format-agnostic extraction, see snapshot_times_from_json)
    local times
    times=$(printf '%s' "$snaps" | snapshot_times_from_json || true)

    if [ -z "$times" ]; then
        err "backup group '${stype}/${sid}' has no snapshots — nothing to verify"
        return 1
    fi

    if printf '%s\n' "$times" | grep -qxF "$stime"; then
        log "snapshot '${SNAPSHOT_ID}' exists"
    else
        # PBS would end verify tasks for this snapshot as "successful" but
        # with no metrics (SKIPPED ... does not exist), so abort here instead
        # of burning every benchmark run on a snapshot that cannot be read.
        err "snapshot time '${stime}' not found for group '${stype}/${sid}' in datastore '${DATASTORE}'"
        err "available snapshot times (most recent):"
        printf '%s\n' "$times" | tail -n 10 | sed 's/^/      /'
        local n_all
        n_all=$(printf '%s\n' "$times" | wc -l)
        if [ "$n_all" -gt 10 ]; then
            err "  showing 10 of ${n_all} — full list:"
            err "  proxmox-backup-debug api get /admin/datastore/${DATASTORE}/snapshots --backup-type ${stype} --backup-id ${sid}"
        fi
        err "re-run with: --snapshot ${stype}/${sid}/<time>"
        return 1
    fi

    # --- other running tasks (best effort, warning only) ---
    # Interactive console sessions are NOT counted: the PBS web shell (xterm.js)
    # runs as task type "termproxy" (shown as "Console" in the web UI), an open
    # console does not load the datastore. The types of the counted tasks are
    # shown in the warning, so it is always clear what is actually running.
    local tasks_json running running_types
    tasks_json=$(proxmox-backup-debug api get /nodes/localhost/tasks --output-format json 2>/dev/null || true)
    running=$(printf '%s' "$tasks_json" \
        | jq '[.[] | select(has("endtime") | not) | select(((.worker_type // .type // "") | ascii_downcase) | IN("console", "termproxy") | not)] | length' 2>/dev/null || true)
    if [ -n "$running" ] && [ "$running" != "0" ]; then
        running_types=$(printf '%s' "$tasks_json" \
            | jq -r '[.[] | select(has("endtime") | not) | select(((.worker_type // .type // "") | ascii_downcase) | IN("console", "termproxy") | not) | (.worker_type // .type // "?")] | unique | join(", ")' 2>/dev/null || true)
        warn "${running} other task(s) currently running in PBS${running_types:+ (types: ${running_types})} — results may be skewed; consider waiting"
    fi
    return 0
}

# ============================================================
# BACKEND DETECTION (informational cache warnings)
# ============================================================
detect_backend() {
    # Best effort only: warn when cold runs cannot actually force physical
    # reads (ZFS ARC / S3 remote backends).
    local cfg path fstype backend
    cfg=$(proxmox-backup-debug api get "/config/datastore/${DATASTORE}" --output-format json 2>/dev/null || true)
    if [ -z "$cfg" ]; then return 0; fi

    # backend type comes from the datastore status endpoint
    backend=$(proxmox-backup-debug api get "/admin/datastore/${DATASTORE}/status" --output-format json 2>/dev/null \
        | jq -r '.["backend-type"] // empty' 2>/dev/null || true)
    if [ "$backend" = "s3" ]; then
        warn "datastore backend is S3: there is no local page cache to drop — 'cold' runs measure remote reads, not physical disk"
        return 0
    fi

    path=$(printf '%s' "$cfg" | jq -r '.path // empty' 2>/dev/null || true)
    if [ -n "$path" ] && [ -d "$path" ]; then
        # Query both sources: df -T may print "-" for unusual filesystems or a
        # versioned magic name like "zfs-2.2.7"; findmnt reads /proc/mountinfo
        # and is the more reliable one on ZFS hosts.
        local fstype_df fstype_fm
        fstype_df=$(df -T "$path" 2>/dev/null | awk 'NR==2{print $2}')
        fstype_fm=$(findmnt -no FSTYPE -T "$path" 2>/dev/null || true)
        fstype="${fstype_fm:-${fstype_df:-unknown}}"
        log "datastore filesystem: ${fstype} (${path})"
        local fs_probe="${fstype_df:-} ${fstype_fm:-}"
        case "$fs_probe" in
            *zfs*|*ZFS*)
                warn "datastore lives on ZFS: drop_caches does not flush the ZFS ARC — repeated 'cold' runs may actually be warm after the first pass"
                ;;
        esac
        # Virtualised / network filesystems: PBS runs inside a VM (virtiofs,
        # 9p) or on a network mount (NFS/CIFS/SMB/SSHFS). The guest-side
        # drop_caches cannot touch the host's cache (e.g. the PVE host's ZFS
        # ARC), so "cold" runs may still be served from host RAM.
        case "$fs_probe" in
            *virtiofs*|*9p*|*fuse*|*FUSE*|*nfs*|*NFS*|*cifs*|*CIFS*|*smb*|*SMB*|*sshfs*)
                warn "datastore is behind a virtualised/network filesystem (${fstype}): the guest's drop_caches does not clear the host-side cache (e.g. the PVE host's ZFS ARC) — 'cold' runs may still be served from host RAM"
                ;;
        esac
    fi
    return 0
}

# ============================================================
# METRICS PARSING
# ============================================================
# Aggregates every "verified X/Y MiB in Z seconds" line of the task log
# (one line per index/archive of the snapshot) into totals.
# Prints: total_read_mib total_decoded_mib total_seconds n_lines
parse_run_metrics() {
    local vlog=$1
    local read_mib decoded_mib seconds n
    read_mib=$(grep -oP 'verified \K[0-9.]+(?=/[0-9.]+ MiB in)' "$vlog" 2>/dev/null | awk '{s+=$1} END{printf "%.2f", s+0}' || true)
    decoded_mib=$(grep -oP 'verified [0-9.]+/\K[0-9.]+(?= MiB in)' "$vlog" 2>/dev/null | awk '{s+=$1} END{printf "%.2f", s+0}' || true)
    seconds=$(grep -oP 'in \K[0-9.]+(?= seconds)' "$vlog" 2>/dev/null | awk '{s+=$1} END{printf "%.2f", s+0}' || true)
    n=$(grep -cP 'verified [0-9.]+/[0-9.]+ MiB in [0-9.]+ seconds' "$vlog" 2>/dev/null || true)
    echo "${read_mib:-0} ${decoded_mib:-0} ${seconds:-0} ${n:-0}"
}

# Extract snapshot timestamps from a snapshots API response (read on stdin)
# as ISO-8601 strings, one per line, sorted.
#
# PBS 4.x returns a flat array of SnapshotListItem objects whose "backup-time"
# is a Unix epoch NUMBER (with flattened "backup-type"/"backup-id" fields),
# e.g. {"data":[{"backup-type":"vm","backup-id":"105","backup-time":1797208220,...}]}.
# Older shapes may carry ISO-8601 strings (as values or as object keys) — all
# are supported here; anything else yields no output. The tr -d '\r'
# normalizes CRLF (the Windows jq build emits CRLF; a no-op on Linux/PBS).
snapshot_times_from_json() {
    jq -r '
        def iso: test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T");
        ( [ .. | strings | select(iso) ]
          + [ .. | objects | keys_unsorted[] | select(iso) ]
          + [ .. | objects | .["backup-time"]? | numbers | todate ]
        )[]
    ' 2>/dev/null | tr -d '\r' | sort -u || true
}

# Returns 0 if a verify task log shows PBS skipped the snapshot because it
# does not exist. PBS ends such tasks as OK with no metrics (see
# verify_backup_dir in src/backup/verify.rs), which is unrecoverable for
# the benchmark.
log_snapshot_missing() {
    grep -qi 'does not exist' "$1" 2>/dev/null
}

# ============================================================
# CORE RUNNER (one cache-mode series for a fixed rt/vt pair)
# ============================================================
# Colored header printed before each cache-mode block so cold/warm runs
# are easy to tell apart in long logs.
mode_hdr() {
    local mode=$1
    local color desc
    case "$mode" in
        cold) color="\033[1;36m"; desc="cache dropped before each run" ;;
        warm) color="\033[1;33m"; desc="cache kept (theoretical max)" ;;
        *)    color="\033[1;35m"; desc="" ;;
    esac
    echo ""
    if [ -n "$desc" ]; then
        echo -e "    ${color}── [${mode}] runs — ${desc} ──\033[0m"
    else
        echo -e "    ${color}── [${mode}] runs ──\033[0m"
    fi
}

# Median of the numbers passed as arguments (sorted, P50, two decimals).
median_of() {
    printf "%s\n" "$@" | sort -n | awk '
        { a[NR]=$1 }
        END {
            if (NR%2==1) m=a[(NR+1)/2]; else m=(a[NR/2]+a[NR/2+1])/2;
            printf "%.2f", m;
        }'
}

# One "Run i/N [mode] (R:.., V:..)" status line. The optional 6th argument is
# the spinner character; without it the line is printed without a spinner.
run_status_line() {
    local i=$1 mode=$2 color=$3 rt=$4 vt=$5 spin=${6:-}
    if [ -n "$spin" ]; then
        printf "\r    Run %d/%d %b[%s]\033[0m (R:%d, V:%d)... %s " \
            "$i" "$RUNS_PER_STEP" "$color" "$mode" "$rt" "$vt" "$spin"
    else
        printf "\r    Run %d/%d %b[%s]\033[0m (R:%d, V:%d)... " \
            "$i" "$RUNS_PER_STEP" "$color" "$mode" "$rt" "$vt"
    fi
}

# Poll a task until it stops or the safety timeout is hit. Sets the global
# WAIT_EXIT_STATUS to the task's exit status (or its last known status).
wait_for_task() {
    local upid=$1 i=$2 mode=$3 color=$4 rt=$5 vt=$6
    local spin='-\|/'
    local spin_idx=0
    local task_state="running"
    local start_ts elapsed
    start_ts=$(date +%s)

    while true; do
        spin_idx=$(( (spin_idx+1) % 4 ))
        run_status_line "$i" "$mode" "$color" "$rt" "$vt" "${spin:$spin_idx:1}"

        local status_json
        status_json=$(proxmox-backup-debug api get "/nodes/localhost/tasks/${upid}/status" --output-format json 2>/dev/null || true)
        task_state=$(printf '%s' "$status_json" | jq -r '.status // "unknown"' 2>/dev/null || echo "unknown")
        WAIT_EXIT_STATUS=$(printf '%s' "$status_json" | jq -r '.exitstatus // "unknown"' 2>/dev/null || echo "unknown")

        [[ "$task_state" == "stopped" ]] && break

        elapsed=$(( $(date +%s) - start_ts ))
        if [ "$elapsed" -ge "$TASK_TIMEOUT" ]; then
            warn "task timeout (${TASK_TIMEOUT}s) — stopping task"
            stop_task "$upid"
            break
        fi
        sleep 1
    done
    CURRENT_UPID=""
}

run_mode_series() {
    local rt=$1
    local vt=$2
    local mode=$3
    local prefix="${OUTPUT_DIR}/rt${rt}_vt${vt}_${mode}"

    # Color used for the [mode] tag on every run line (see mode_hdr).
    local mode_color="\033[1;35m"
    case "$mode" in
        cold) mode_color="\033[1;36m" ;;
        warm) mode_color="\033[1;33m" ;;
    esac

    local stype="${SNAPSHOT_ID%%/*}"
    local rest="${SNAPSHOT_ID#*/}"
    local sid="${rest%%/*}"
    local stime="${rest#*/}"
    local stimestamp
    stimestamp=$(date -u -d "$stime" +%s 2>/dev/null) || { err "cannot parse time: $stime"; return 1; }

    local endpoint="/admin/datastore/${DATASTORE}/verify"
    local ns_arg=()
    if [ -n "${NAMESPACE:-}" ]; then
        ns_arg=(--ns "$NAMESPACE")
    fi

    local speeds=() decodes=() times=()
    local ok_runs=0
    local i

    mode_hdr "$mode"

    for i in $(seq 1 "$RUNS_PER_STEP"); do
        local vlog="${prefix}_verify_${i}.log"
        local ilog="${prefix}_iostat_${i}.log"

        # Drop caches to force physical disk reads (cold mode only)
        if [ "$mode" = "cold" ]; then
            sync && echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || warn "drop_caches failed (continuing)"
        fi

        # Start task (--ignore-verified false forces re-verification)
        # NOTE: json output is mandatory — in text mode the debug tool blocks
        # and streams the task log until completion instead of returning the UPID.
        local upid
        upid=$(proxmox-backup-debug api create "$endpoint" \
            --backup-type "$stype" \
            --backup-id "$sid" \
            --backup-time "$stimestamp" \
            "${ns_arg[@]}" \
            --read-threads "$rt" \
            --verify-threads "$vt" \
            --ignore-verified false \
            --output-format json 2>/dev/null | jq -r '.' 2>/dev/null || true)

        if [[ ! "$upid" =~ ^UPID: ]]; then
            err "Failed to start the verify task (readers=$rt, workers=$vt, mode=$mode) — check 'journalctl -u proxmox-backup-api' on the PBS host"
            continue
        fi
        CURRENT_UPID="$upid"

        # Start iostat in background
        iostat -xz 2 > "$ilog" 2>&1 & IOSTAT_PID=$!

        # Wait for completion (with safety timeout), then print the final status
        wait_for_task "$upid" "$i" "$mode" "$mode_color" "$rt" "$vt"
        run_status_line "$i" "$mode" "$mode_color" "$rt" "$vt"

        if [[ "$WAIT_EXIT_STATUS" == "OK" ]] || [[ "$WAIT_EXIT_STATUS" == WARNINGS* ]]; then
            echo -e "\033[1;32mDONE\033[0m"
        else
            echo -e "\033[1;31mERROR (${WAIT_EXIT_STATUS:-timeout/unknown})\033[0m"
        fi

        stop_iostat

        # Fetch task log and parse aggregated metrics (all index/archive lines)
        proxmox-backup-manager task log "$upid" > "$vlog" 2>/dev/null || true

        local read_mib decoded_mib total_sec n_lines
        read -r read_mib decoded_mib total_sec n_lines <<< "$(parse_run_metrics "$vlog")"

        if [ "${n_lines:-0}" -ge 1 ] && awk -v s="${total_sec:-0}" 'BEGIN{exit !(s>0)}'; then
            local run_read_speed run_decode_speed
            run_read_speed=$(awk -v r="$read_mib" -v s="$total_sec" 'BEGIN{printf "%.2f", r/s}')
            run_decode_speed=$(awk -v d="$decoded_mib" -v s="$total_sec" 'BEGIN{printf "%.2f", d/s}')
            speeds+=("$run_read_speed")
            decodes+=("$run_decode_speed")
            times+=("$total_sec")
            ok_runs=$((ok_runs+1))
            printf "      verified: %s MiB in %s sec | read: %s MiB/s | decode: %s MiB/s\n" \
                "$read_mib" "$total_sec" "$run_read_speed" "$run_decode_speed"
        else
            if log_snapshot_missing "$vlog"; then
                err "      PBS skipped the task: the snapshot does not exist"
                grep -i 'SKIPPED' "$vlog" 2>/dev/null | head -n 2 | sed 's/^/        /' || true
                err "      aborting — the snapshot was probably removed after the preflight"
                err "      check --snapshot / SNAPSHOT_ID and re-run"
                exit 1
            fi
            if grep -q 'could not acquire snapshot lock' "$vlog" 2>/dev/null; then
                err "      PBS skipped the task: the snapshot is locked by another operation"
                grep -i 'SKIPPED' "$vlog" 2>/dev/null | head -n 2 | sed 's/^/        /' || true
                warn "      a backup/prune/verify job is probably running — consider waiting"
            fi
            warn "      no 'verified' metrics found in task log (run not counted)"
        fi
    done

    if [ "$ok_runs" -eq 0 ]; then
        err "    all runs failed for readers=$rt workers=$vt mode=$mode — step has no usable data"
        rm -f "${prefix}_speed"
        return 1
    fi
    if [ "$ok_runs" -lt "$RUNS_PER_STEP" ]; then
        warn "    only ${ok_runs}/${RUNS_PER_STEP} runs succeeded — statistics are based on the successful runs"
    fi

    local median_read median_decode median_time max_time
    median_read=$(median_of "${speeds[@]}")
    median_decode=$(median_of "${decodes[@]}")
    median_time=$(median_of "${times[@]}")
    max_time=$(printf "%.2f" "$(printf "%s\n" "${times[@]}" | sort -n | tail -n 1)")

    echo "$median_read $median_decode $median_time $max_time $ok_runs $RUNS_PER_STEP" > "${prefix}_speed"

    # Label column padded so the numbers START in the same column; the
    # "value + unit" segment is padded to a fixed width so the opening
    # brackets "(" also line up. Content after "(" is untouched.
    local col=16 pad
    pad=$(( col - ${#median_read} - 6 )); [ "$pad" -lt 0 ] && pad=0   # " MiB/s" = 6 chars
    printf '    -> [%s] %-18s \033[1;32m%s\033[0m MiB/s%*s(decode: \033[1;32m%s\033[0m MiB/s)\n' \
        "$mode" "Median read speed:" "$median_read" "$pad" '' "$median_decode"
    pad=$(( col - ${#median_time} - 4 )); [ "$pad" -lt 0 ] && pad=0   # " sec" = 4 chars
    printf '    -> [%s] %-18s \033[1;32m%s\033[0m sec%*s(max: \033[1;32m%s\033[0m sec) — %d/%d runs counted\n' \
        "$mode" "Median time:" "$median_time" "$pad" '' "$max_time" "$ok_runs" "$RUNS_PER_STEP"
    return 0
}

# Run one (readers, workers) step in all configured cache modes.
# Returns success only if the PRIMARY mode produced usable data.
run_verify_step() {
    local rt=$1 vt=$2
    rt=$(clamp_threads "$rt")
    vt=$(clamp_threads "$vt")

    local modes=()
    case "$CACHE_MODE" in
        warm) modes=("warm") ;;
        both) modes=("cold" "warm") ;;
        *)    modes=("cold") ;;
    esac

    local mode
    local primary_ok=0
    for mode in "${modes[@]}"; do
        if run_mode_series "$rt" "$vt" "$mode"; then
            if [ "$mode" = "$PRIMARY_MODE" ]; then primary_ok=1; fi
        fi
    done

    if [ "$primary_ok" -eq 1 ]; then return 0; else return 1; fi
}

# Merge the recommended values into an existing tuning string, preserving
# all other options (PBS 'datastore update --tuning' replaces the whole string).
merge_tuning() {
    local cur=$1 rt=$2 vt=$3
    local out="" kv
    local has_r=0 has_v=0
    local -a parts
    IFS=',' read -ra parts <<< "$cur"
    for kv in "${parts[@]}"; do
        if [ -z "$kv" ]; then continue; fi
        case "$kv" in
            default-verification-readers=*)
                kv="default-verification-readers=${rt}"; has_r=1 ;;
            default-verification-workers=*)
                kv="default-verification-workers=${vt}"; has_v=1 ;;
        esac
        if [ -n "$out" ]; then out+=","; fi
        out+="$kv"
    done
    if [ "$has_r" -eq 0 ]; then
        if [ -n "$out" ]; then out+=","; fi
        out+="default-verification-readers=${rt}"
    fi
    if [ "$has_v" -eq 0 ]; then
        if [ -n "$out" ]; then out+=","; fi
        out+="default-verification-workers=${vt}"
    fi
    echo "$out"
}

# ============================================================
# OVERSUBSCRIPTION PROBE
# ============================================================
# Measures what "too many threads" actually costs on the user's backend:
# after the plateau is found, control points beyond it (2x, 4x, maximum)
# are run (or reused from the main scan) and the speed/time overhead
# versus the plateau is reported.
#
# $1: "readers" | "workers" — which dimension to probe
# $2: plateau value (the recommendation)
# $3: fixed readers value (used by the workers probe)
# $4: fixed workers value (used by the readers probe)
probe_oversubscription() {
    local label=$1 plateau=$2 frt=$3 fvt=$4
    if [ "$plateau" -le 0 ]; then return 0; fi

    local res_base speed_base time_base
    if [ "$label" = "readers" ]; then
        res_base="${OUTPUT_DIR}/rt${plateau}_vt${fvt}_${PRIMARY_MODE}_speed"
    else
        res_base="${OUTPUT_DIR}/rt${frt}_vt${plateau}_${PRIMARY_MODE}_speed"
    fi
    if [ ! -f "$res_base" ]; then
        warn "oversubscription probe skipped — no baseline data for ${label}=${plateau}"
        return 0
    fi
    read -r speed_base _ time_base _ _ _ < "$res_base"

    sub_hdr "Oversubscription probe (${label} beyond the plateau)"
    log "plateau ${label}=${plateau}: ${speed_base} MiB/s median"

    # Candidate points: 2x and 4x the plateau, plus the maximum (deduplicated)
    local -a points=()
    local cand existing dup
    for cand in $((plateau * 2)) $((plateau * 4)) "$MAX_THREADS"; do
        if [ "$cand" -gt "$plateau" ] && [ "$cand" -le "$MAX_THREADS" ]; then
            dup=0
            for existing in "${points[@]}"; do
                if [ "$existing" -eq "$cand" ]; then dup=1; fi
            done
            if [ "$dup" -eq 0 ]; then points+=("$cand"); fi
        fi
    done
    if [ ${#points[@]} -eq 0 ]; then
        log "plateau is already at the maximum — nothing to probe"
        return 0
    fi

    local p rt vt res median time spct tpct
    for p in "${points[@]}"; do
        if [ "$label" = "readers" ]; then rt=$p; vt=$fvt; else rt=$frt; vt=$p; fi
        res="${OUTPUT_DIR}/rt${rt}_vt${vt}_${PRIMARY_MODE}_speed"

        # Reuse existing results from the main scan when available
        if [ ! -f "$res" ]; then
            run_verify_step "$rt" "$vt" || true
        fi
        if [ ! -f "$res" ]; then
            warn "probe point ${label}=${p} produced no data — skipped"
            continue
        fi

        read -r median _ time _ _ _ < "$res"
        spct=$(awk -v a="$speed_base" -v b="$median" 'BEGIN{ if(a>0) printf "%.1f", (b-a)/a*100; else print 0 }')
        tpct=$(awk -v a="$time_base" -v b="$time" 'BEGIN{ if(a>0) printf "%.1f", (b-a)/a*100; else print 0 }')
        echo -e "    ${label}=${p}: \033[1;36m${median} MiB/s\033[0m (${spct}% speed vs plateau) | ${time}s (${tpct}% time vs plateau)"
    done
}

# ============================================================
# DIMENSION SCAN (shared by phase 1 and phase 2)
# ============================================================
# Scan one thread dimension from 1 up to its maximum, stopping on a plateau
# (3 consecutive steps without >=1% gain over the peak) or after 3 consecutive
# failed steps. The recommendation is the smallest value reaching THRESHOLD_PCT
# of the peak median.
#
# $1: dimension name — "readers" or "workers"
# $2: fixed value of the other dimension (baseline workers / best readers)
# $3: phase number (1 or 2), used in the log line
scan_dimension() {
    local dim=$1 fixed=$2 phase=$3
    local max_n label

    if [ "$dim" = "readers" ]; then
        max_n=$MAX_READERS
        label="readers"
        hdr "PHASE ${phase}: Finding optimal readers"
        log "Using $fixed verify workers as the fixed baseline for reader testing."
    else
        max_n=$(clamp_threads "$(get_logical_cores)")
        label="workers"
        hdr "PHASE ${phase}: Finding optimal workers (using $fixed readers)"
        log "Testing workers from 1 to $max_n (min of logical cores and the PBS limit ${MAX_THREADS})."
    fi

    local n rt vt res_file max_bw="0" median gain m gain_color="\033[1;32m"
    local drop_count=0 fail_count=0 last_n=0

    for n in $(seq 1 "$max_n"); do
        if [ "$dim" = "readers" ]; then
            rt=$n; vt=$fixed
            sub_hdr "Testing readers=$n"
        else
            rt=$fixed; vt=$n
            sub_hdr "Testing workers=$n (readers=$fixed)"
        fi
        res_file="${OUTPUT_DIR}/rt${rt}_vt${vt}_${PRIMARY_MODE}_speed"

        if ! run_verify_step "$rt" "$vt" || [ ! -f "$res_file" ]; then
            fail_count=$((fail_count + 1))
            warn "step ${label}=$n produced no usable data (${fail_count}/3 consecutive failures)"
            if [ "$fail_count" -ge 3 ]; then
                err "3 consecutive failed steps — stopping ${label} testing"
                break
            fi
            continue
        fi
        fail_count=0
        last_n=$n

        read -r median dummy1 dummy2 dummy3 dummy4 dummy5 < "$res_file"

        # Compare to max_bw (the absolute peak)
        if awk -v p="$max_bw" 'BEGIN{ exit !(p > 0) }'; then
            gain=$(awk -v a="$max_bw" -v b="$median" 'BEGIN{ if(a>0) printf "%.1f", (b-a)/a*100; else print 0 }')
            if awk -v g="$gain" 'BEGIN{ exit !(g < 1) }'; then
                gain_color="\033[1;33m"   # below the 1% gain threshold — bold yellow
            else
                gain_color="\033[1;32m"   # real gain — bold green
            fi
            echo ""
            log "gain vs peak ($max_bw): ${gain_color}${gain}%\033[0m"

            if awk -v g="$gain" 'BEGIN{ exit !(g < 1) }'; then
                drop_count=$((drop_count + 1))
                warn "performance drop (${drop_count}/3)"
            else
                drop_count=0
            fi

            if [ "$drop_count" -ge 3 ]; then
                warn "plateau detected — stopping ${label} testing"
                break
            fi
        fi

        # Update max_bw (the absolute peak) if current is better
        if awk -v a="$median" -v b="$max_bw" 'BEGIN{exit !(a>b)}'; then
            max_bw=$median
        fi
    done

    # Recommend the smallest value reaching THRESHOLD_PCT of the peak —
    # maximum speed at the minimal thread count. Which curve this applies to
    # is decided by PRIMARY_MODE (cold: the disk-bound optimum; warm: the
    # cache-resident optimum, safe on disk-bound datastores).
    local threshold rec="0"
    threshold=$(awk -v m="$max_bw" -v p="$THRESHOLD_PCT" 'BEGIN{printf "%.2f", m*(p/100)}')

    for n in $(seq 1 "$last_n"); do
        if [ "$dim" = "readers" ]; then rt=$n; vt=$fixed; else rt=$fixed; vt=$n; fi
        res_file="${OUTPUT_DIR}/rt${rt}_vt${vt}_${PRIMARY_MODE}_speed"
        if [ -f "$res_file" ]; then
            m=$(awk '{print $1}' "$res_file")
            if awk -v a="$m" -v t="$threshold" 'BEGIN{exit !(a>=t)}'; then
                rec=$n
                break
            fi
        fi
    done

    if [ "$dim" = "readers" ]; then REC_READERS=$rec; else REC_WORKERS=$rec; fi
    log "Phase ${phase} complete. Recommended ${label}: \033[1;36m$rec\033[0m (Max median: $max_bw MiB/s)"

    if [ "$PROBE_OVERSUBSCRIPTION" -eq 1 ]; then
        if [ "$dim" = "readers" ]; then
            probe_oversubscription "readers" "$rec" 0 "$fixed"
        else
            probe_oversubscription "workers" "$rec" "$fixed" 0
        fi
    fi
}

# ============================================================
# FINAL OUTPUT
# ============================================================
print_apply_command() {
    local cur tuning_cmd
    cur=$(proxmox-backup-debug api get "/config/datastore/${DATASTORE}" --output-format json 2>/dev/null \
        | jq -r '.tuning // empty' 2>/dev/null || true)

    if [ -n "$cur" ]; then
        log "current datastore tuning: '$cur'"
        tuning_cmd=$(merge_tuning "$cur" "$REC_READERS" "$REC_WORKERS")
        warn "note: --tuning replaces the whole tuning string; the command below preserves your other options"
    else
        tuning_cmd="default-verification-readers=${REC_READERS},default-verification-workers=${REC_WORKERS}"
    fi

    echo -e "   proxmox-backup-manager datastore update ${DATASTORE} \\"
    echo -e "     --tuning ${tuning_cmd}"
}

# ============================================================
# MAIN
# ============================================================
main() {
    set_defaults
    load_config_file
    parse_args "$@"
    prompt_missing
    validate_config
    check_all || exit 1
    print_settings

    # Real preflight against the PBS API (version, datastore, snapshot, tasks)
    api_preflight || exit 1

    if [ "$CHECK_ONLY" -eq 1 ]; then
        log "preflight passed — re-run without --check-only to execute the benchmark"
        exit 0
    fi

    detect_backend

    local base_vt
    base_vt=$(clamp_threads "$(get_logical_cores)")
    scan_dimension readers "$base_vt" 1

    local phase1_empty=0
    if [ "$REC_READERS" -eq 0 ]; then
        phase1_empty=1
        warn "phase 1 produced no usable data — phase 2 will run with readers=1"
        REC_READERS=1
    fi

    scan_dimension workers "$REC_READERS" 2

    # Without any usable data there is nothing to recommend — exiting with an
    # error is more honest than printing a fallback tuning and an apply command.
    if [ "$phase1_empty" -eq 1 ] && [ "$REC_WORKERS" -eq 0 ]; then
        err "no verify step produced usable data — cannot recommend thread counts"
        err "review the messages above and the task logs in ${OUTPUT_DIR}, then re-run"
        exit 1
    fi

    if [ "$REC_WORKERS" -eq 0 ]; then
        REC_WORKERS=$(clamp_threads "$(get_logical_cores)")
        warn "no worker step succeeded — falling back to logical core count ($REC_WORKERS)"
    fi

    hdr "FINAL RECOMMENDATION"
    echo -e " Optimal Read Threads (Readers)  : \033[1;36m$REC_READERS\033[0m"
    echo -e " Optimal Verify Threads (Workers): \033[1;36m$REC_WORKERS\033[0m"
    echo ""
    echo -e "\033[1;32m[+]\033[0m To apply these settings in PBS, run:"
    print_apply_command
    echo ""

    if [ "$CACHE_MODE" = "both" ]; then
        log "The recommendation above is based on the '${PRIMARY_MODE}' numbers."
        log "Warm-cache results (theoretical maximum, CPU/RAM-bound) are in ${OUTPUT_DIR}/*_warm_speed files."
        log "Real verify jobs often run partially warm, so production speeds can exceed this cold benchmark."
        if [ "$PRIMARY_MODE" = "cold" ]; then
            log "tip: --recommend-mode warm drives the recommendation by the warm numbers"
            log "     (the disk plateaus early, but cache-resident speed still scales with threads)"
        fi
    fi

    log "Logs are available in $OUTPUT_DIR"
    log "done"
}

main "$@"