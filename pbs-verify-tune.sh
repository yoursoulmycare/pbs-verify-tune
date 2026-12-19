#!/usr/bin/env bash
# ==============================================================================
# pbs-verify-tune.sh
# Tune verification threads for Proxmox Backup Server (PBS).
#
# This script automates the process of finding the optimal number of read
# and verify threads for your specific hardware by running adaptive tests.
# Uses Median (P50) for robust performance evaluation.
# Compares new results against the accepted best to detect plateaus: a step
# counts as progress only when it beats the best by more than TOLERANCE_PCT.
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

# Force C locale: consistent decimal point for printf/awk/sort on any host locale
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/pbs-verify-tune.conf"
OUTPUT_DIR="/tmp/pbs-verify-tune"
THRESHOLD_PCT=98
PBS_MIN_VERSION="4.1"
VERSION="2.1.0"
MAX_THREADS=32              # PBS hard limit for read/verify threads (1..32)

# Global variables to store final recommendations
REC_READERS="0"
REC_WORKERS="0"
REC_READERS_ALT="0"          # secondary-curve recommendation (CACHE_MODE=both)
REC_WORKERS_ALT="0"
ALT_MODE=""                  # secondary curve name when CACHE_MODE=both
declare -A MODE_DONE         # cache curves that plateaued; not measured again in the current scan
SCAN_MODE=""                 # when non-empty: the current scan is limited to this single cache curve

# Runtime state (used by the cleanup trap on interrupt)
CURRENT_UPID=""
IOSTAT_PID=""
WAIT_EXIT_STATUS=""
CHECK_ONLY=0
PROBE_OVERSUBSCRIPTION=0
DECODE_SCAN=0               # informational decode saturation scan (--decode-scan, opt-in)
DECODE_PEAK=""              # decode peak found by that scan (the "decode saturation" row near FINAL RECOMMENDATION)
DECODE_PEAK_N=0             # workers value where the decode peak was observed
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
# Phase-complete summary header: the blue [--] marker (same colour as the
# sub-header marker) with PLAIN text — the text colour is untouched, only the
# marker switches from the green [+] log marker.
done_hdr() { echo -e "\n\033[1;34m[--]\033[0m $*"; }
# Continuation header: the look of a PHASE header ([---] + bold white text)
# but the marker stays BLUE — the phase continues, it is not a new one.
cont_hdr() { echo -e "\n\033[1;34m[---]\033[0m \033[1;37m$*\033[0m"; }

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
      --recommend-mode MODE   cold | warm: which curve is the primary
                              recommendation in 'both' mode (default: cold;
                              in 'both' mode the final output shows a separate
                              recommendation for each curve)
      --tolerance PCT         result tolerance, 0-50 (default: 5): a step
                              counts as progress only if it beats the current
                              best by more than this; gains at or below it are
                              drops toward the plateau stop
      --decode-scan           after the warm workers plateau, keep measuring
                              to find where decode throughput saturates
                              (informational; does not affect the
                              recommendation; default: off)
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
            --tolerance=*)      TOLERANCE_PCT="${1#*=}" ;;
            --tolerance)        need_value "$@"; TOLERANCE_PCT="$2"; shift ;;
            --probe-oversubscription) PROBE_OVERSUBSCRIPTION=1 ;;
            --decode-scan)   DECODE_SCAN=1 ;;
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
    TOLERANCE_PCT="${TOLERANCE_PCT:-5}"
    PROBE_OVERSUBSCRIPTION="${PROBE_OVERSUBSCRIPTION:-0}"
    DECODE_SCAN="${DECODE_SCAN:-0}"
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
    case "$DECODE_SCAN" in
        true|yes|on)  DECODE_SCAN=1 ;;
        false|no|off) DECODE_SCAN=0 ;;
        0|1) ;;
        *)
            warn "DECODE_SCAN='${DECODE_SCAN}' is invalid — using 0"
            DECODE_SCAN=0
            ;;
    esac

    # Result tolerance: a step counts as progress only if it beats the current
    # best by MORE than this percent; gains at or below it (including zero) are
    # drops toward the plateau counters.
    if ! [[ "$TOLERANCE_PCT" =~ ^[0-9]+([.][0-9]+)?$ ]] || ! awk -v t="$TOLERANCE_PCT" 'BEGIN{exit !(t>=0 && t<=50)}'; then
        warn "TOLERANCE_PCT='${TOLERANCE_PCT}' is invalid (use 0..50) — using 5"
        TOLERANCE_PCT=5
    fi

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

    # Secondary curve for the dual recommendation (both mode only)
    if [ "$CACHE_MODE" = "both" ]; then
        if [ "$PRIMARY_MODE" = "cold" ]; then ALT_MODE="warm"; else ALT_MODE="cold"; fi
    else
        ALT_MODE=""
    fi
}

print_settings() {
    sub_hdr "Effective settings"
    echo -e " Datastore:              \033[1;36m${DATASTORE}\033[0m"
    echo -e " Snapshot:               \033[1;36m${SNAPSHOT_ID}\033[0m"
    if [ -n "${NAMESPACE:-}" ]; then
        echo -e " Namespace:              ${NAMESPACE}"
    fi
    if [ "$CACHE_MODE" = "both" ]; then
        echo -e " Cache mode:             \033[1;36m${CACHE_MODE}\033[0m (primary: ${PRIMARY_MODE}, secondary: ${ALT_MODE})"
    else
        echo -e " Cache mode:             \033[1;36m${CACHE_MODE}\033[0m (recommendation based on ${PRIMARY_MODE})"
    fi
    echo -e " Result tolerance:       ${TOLERANCE_PCT}% (progress must beat the best by more)"
    echo -e " Runs per step:          ${RUNS_PER_STEP}"
    echo -e " Max readers:            ${MAX_READERS}"
    echo -e " Run timeout:            ${TASK_TIMEOUT}s"
    if [ "$PROBE_OVERSUBSCRIPTION" -eq 1 ]; then
        echo -e " Oversubscription probe: \033[1;32menabled\033[0m"
    else
        echo -e " Oversubscription probe: disabled"
    fi
    if [ "$DECODE_SCAN" -eq 1 ]; then
        echo -e " Decode scan:            \033[1;32menabled\033[0m"
    else
        echo -e " Decode scan:            disabled"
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

# Separator between the per-run results and the median summary: a dashed line
# the width of the mode header (49 chars: 21 dashes + 23 spaces + 5 dots),
# fading into a dotted tail. Same line for every mode, colored per mode.
sep_line() {
    local mode=$1
    local color
    case "$mode" in
        cold) color="\033[1;36m" ;;
        warm) color="\033[1;33m" ;;
        *)    color="\033[1;35m" ;;
    esac
    echo -e "    ${color}─── ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ · · · · ·\033[0m"
}

# One comparison line per measured cache mode: this run vs the gated best so
# far (the best that passed the tolerance gate), speed (MiB/s) and time (sec).
# $1: mode (cold|warm)  $2: this-run speed  $3: gated-best speed  $4: this-run time  $5: best time
run_results_line() {
    local mode=$1 sp=$2 bsp=$3 tm=$4 btm=$5
    local color sp_pct tm_pct sp_col tm_col
    case "$mode" in
        cold) color="\033[1;36m" ;;
        warm) color="\033[1;33m" ;;
        *)    color="\033[1;35m" ;;
    esac
    sp_pct=$(awk -v a="$bsp" -v b="$sp" 'BEGIN{ if(a>0) printf "%+.1f", (b-a)/a*100; else print "+0.0" }')
    tm_pct=$(awk -v a="$btm" -v b="$tm" 'BEGIN{ if(a>0) printf "%+.1f", (b-a)/a*100; else print "+0.0" }')
    # Percentages: faster = green, slower = yellow.
    # Speed: + faster than best (green) / - slower (yellow). Time: - faster (green) / + slower (yellow).
    case "$sp_pct" in -*) sp_col="\033[1;33m" ;; *) sp_col="\033[1;32m" ;; esac
    case "$tm_pct" in -*) tm_col="\033[1;32m" ;; *) tm_col="\033[1;33m" ;; esac
    echo -e "\033[1;32m[+]\033[0m ${color}[${mode}]\033[0m this run $sp VS gated-best $bsp MiB/s (${sp_col}${sp_pct}%\033[0m) | this run $tm VS gated-best $btm sec (${tm_col}${tm_pct}%\033[0m)"
}

# ANSI color code for a cache-mode label (cold: cyan, warm: yellow — the same
# palette as the run separator and the per-step comparison lines).
mode_color() {
    case "$1" in
        cold) printf '\033[1;36m' ;;
        warm) printf '\033[1;33m' ;;
        *)    printf '\033[1;35m' ;;
    esac
}

# One line of the phase summary block:
#     <mode>: <rec> (<speed> MiB/s)
# Indented to sit under the word "Phase" of the log line; the mode name uses
# the mode color, the recommended value bold cyan in a right-aligned column
# so the lines of a stacked block line up; the speed AT the recommendation
# (what you actually get, not the raw peak) is right-aligned to display width
# $4 so the units (MiB/s) end at the same column on every line. (Escapes live
# in the format string only — printf %s prints argument text verbatim.)
# $1: mode (cold|warm)  $2: recommended value  $3: speed at rec  $4: width
phase_result_line() {
    local mode=$1 val=$2 sp=$3 pw=$4
    printf '    %s%s:\033[0m \033[1;36m%2s\033[0m (%*s MiB/s)\n' \
        "$(mode_color "$mode")" "$mode" "$val" "$pw" "$sp"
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

    # Visual separator between the per-run results and the median summary
    sep_line "$mode"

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
    # The runs counter is shown only when runs are missing: in the normal case
    # every run is already visible above and a full sample needs no reminder
    # (a partial failure also prints its own warning earlier).
    local counted=""
    if [ "$ok_runs" -lt "$RUNS_PER_STEP" ]; then
        counted=" — ${ok_runs}/${RUNS_PER_STEP} runs counted"
    fi
    printf '    -> [%s] %-18s \033[1;32m%s\033[0m sec%*s(max: \033[1;32m%s\033[0m sec)%s\n' \
        "$mode" "Median time:" "$median_time" "$pad" '' "$max_time" "$counted"
    return 0
}

# Run one (readers, workers) step in all configured cache modes that have not
# plateaued yet (MODE_DONE), or only in the single SCAN_MODE curve when a
# single-curve scan is active. Returns success if the FOCUS mode (SCAN_MODE
# when set, otherwise PRIMARY_MODE) produced usable data; when the focus curve
# has already plateaued, data from any active curve suffices. With everything
# plateaued there is nothing to run (rc 0).
run_verify_step() {
    local rt=$1 vt=$2
    rt=$(clamp_threads "$rt")
    vt=$(clamp_threads "$vt")

    local modes=()
    if [ -n "$SCAN_MODE" ]; then
        # Single-curve scan (all workers scans are per-curve: the primary
        # curve at the primary readers, the secondary at its own): only that
        # cache curve is measured.
        modes=("$SCAN_MODE")
    else
        case "$CACHE_MODE" in
            warm) modes=("warm") ;;
            both) modes=("cold" "warm") ;;
            *)    modes=("cold") ;;
        esac
    fi

    # The curve this step is judged on: the scanned curve when SCAN_MODE is
    # set, otherwise the primary curve.
    local focus=$PRIMARY_MODE
    [ -n "$SCAN_MODE" ] && focus=$SCAN_MODE

    local mode
    local focus_ok=0 any_ok=0 ran=0
    for mode in "${modes[@]}"; do
        # A curve that already plateaued is not measured again — its data
        # from earlier steps stays on disk for the recommendation.
        if [ -n "${MODE_DONE[$mode]:-}" ]; then
            continue
        fi
        ran=1
        if run_mode_series "$rt" "$vt" "$mode"; then
            any_ok=1
            if [ "$mode" = "$focus" ]; then focus_ok=1; fi
        fi
    done

    # Nothing left to measure (all curves plateaued) — the caller stops the scan.
    if [ "$ran" -eq 0 ]; then return 0; fi

    # Success: the focus curve produced data; when the focus curve has already
    # plateaued, any active curve's data is enough.
    if [ -n "${MODE_DONE[$focus]:-}" ]; then
        if [ "$any_ok" -eq 1 ]; then return 0; else return 1; fi
    fi
    if [ "$focus_ok" -eq 1 ]; then return 0; else return 1; fi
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

    # The curve this probe belongs to: the scanned curve when a single-curve
    # scan is active (every workers scan is per-curve), otherwise the primary
    # curve.
    local focus=$PRIMARY_MODE
    [ -n "$SCAN_MODE" ] && focus=$SCAN_MODE

    local res_base speed_base time_base
    if [ "$label" = "readers" ]; then
        res_base="${OUTPUT_DIR}/rt${plateau}_vt${fvt}_${focus}_speed"
    else
        res_base="${OUTPUT_DIR}/rt${frt}_vt${plateau}_${focus}_speed"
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
        res="${OUTPUT_DIR}/rt${rt}_vt${vt}_${focus}_speed"

        # Reuse existing results from the main scan when available. The probe
        # needs only its own curve: call run_mode_series directly, so a
        # plateaued curve (marked in MODE_DONE) does not block the probe and
        # no runs of the other curve are wasted on probe points.
        if [ ! -f "$res" ]; then
            run_mode_series "$rt" "$vt" "$focus" || true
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
# RECOMMENDATION (98%-of-peak rule)
# ============================================================
# Smallest thread count whose median reaches THRESHOLD_PCT of the RAW peak of
# one curve — maximum speed at the minimal thread count. The peak is the raw
# observed maximum (no tolerance gate), so a gain inside the tolerance band
# still raises the threshold the recommendation is chosen by.
#
# $1: dimension ("readers"|"workers")   $2: fixed value of the other dimension
# $3: cache mode (cold|warm)            $4: last successfully measured n
# $5: raw peak median of that curve
# Prints the recommendation (0 when no data matches).
rec_for_mode() {
    local dim=$1 fixed=$2 mode=$3 last_n=$4 peak=$5
    local n rt vt res_file m threshold
    if ! awk -v p="$peak" 'BEGIN{ exit !(p > 0) }'; then
        echo 0
        return 0
    fi
    threshold=$(awk -v m="$peak" -v p="$THRESHOLD_PCT" 'BEGIN{printf "%.2f", m*(p/100)}')
    for n in $(seq 1 "$last_n"); do
        if [ "$dim" = "readers" ]; then rt=$n; vt=$fixed; else rt=$fixed; vt=$n; fi
        res_file="${OUTPUT_DIR}/rt${rt}_vt${vt}_${mode}_speed"
        [ -f "$res_file" ] || continue
        m=$(awk '{print $1}' "$res_file")
        if awk -v a="$m" -v t="$threshold" 'BEGIN{exit !(a>=t)}'; then
            echo "$n"
            return 0
        fi
    done
    echo 0
}

# Median read speed at the recommended value — the number shown in the phase
# summary line (the speed you actually get at the recommendation, not the raw
# peak). $1: dim  $2: fixed  $3: mode  $4: recommended value.
rec_speed() {
    local dim=$1 fixed=$2 mode=$3 n=$4 rt vt res
    case "$n" in ''|0) echo "0"; return 0 ;; esac
    if [ "$dim" = "readers" ]; then rt=$n; vt=$fixed; else rt=$fixed; vt=$n; fi
    res="${OUTPUT_DIR}/rt${rt}_vt${vt}_${mode}_speed"
    if [ -f "$res" ]; then awk '{print $1}' "$res"; else echo "0"; fi
}

# Footnote printed under a phase summary: explains that the recommendation is
# the smallest thread count reaching THRESHOLD_PCT of the curve peak, and where
# each peak was observed. Takes one (mode peak peak_n) group per curve; a single
# group is labelled "peak", several groups are labelled by their cache mode.
# Groups without data (peak 0/empty) are skipped; with no data at all nothing
# is printed. The [i] marker is bold white (like the other block markers),
# the rule sentence carries no leading word, and the parenthesised detail is
# indented under it; a blank line separates the footnote from the summary so
# the two blocks read apart.
# $1: dimension label ("readers"|"workers"); then the groups.
rec_note() {
    local dim=$1; shift
    local -a groups=()
    local mode pk pn
    while [ $# -ge 3 ]; do
        mode=$1; pk=$2; pn=$3; shift 3
        case "$pk" in ''|0) continue ;; esac
        groups+=("$mode|$pk|$pn")
    done
    [ "${#groups[@]}" -eq 0 ] && return 0
    local joined="" g seg
    for g in "${groups[@]}"; do
        mode=${g%%|*}; pk=${g#*|}; pk=${pk%%|*}; pn=${g##*|}
        if [ "${#groups[@]}" -eq 1 ]; then
            seg="peak: $pk MiB/s at $dim=$pn"
        else
            seg="$mode: $pk MiB/s at $dim=$pn"
        fi
        if [ -z "$joined" ]; then joined="$seg"; else joined="$joined; $seg"; fi
    done
    echo ""
    printf '\033[1;37m[i]\033[0m smallest number of threads reaching %s%% of the curve peak\n' "$THRESHOLD_PCT"
    printf '    (%s)\n' "$joined"
}

# ============================================================
# DIMENSION SCAN (shared by phase 1 and phase 2)
# ============================================================
# Scan one thread dimension from 1 up to its maximum, stopping on a plateau
# (3 consecutive steps that do not beat the accepted best by more than
# TOLERANCE_PCT — counted per curve; in 'both' mode ALL curves must plateau)
# or after 3 consecutive failed steps. The recommendation is the smallest
# value reaching THRESHOLD_PCT of the RAW peak median of that curve.
#
# $1: dimension name — "readers" or "workers"
# $2: fixed value of the other dimension (baseline workers / best readers)
# $3: phase number (1 or 2), used in the log line
# $4 (optional): single-curve scan — limit the scan to this cache curve. Every
#    workers scan runs per-curve (main() passes the primary or the secondary
#    curve); omit to measure all CACHE_MODE curves at once (readers phase).
scan_dimension() {
    local dim=$1 fixed=$2 phase=$3
    SCAN_MODE="${4:-}"       # empty = all curves of CACHE_MODE
    local max_n label
    local curve_label=""
    [ -n "$SCAN_MODE" ] && curve_label="${SCAN_MODE} curve"
    # Secondary scan: the workers scan of the ALT curve ('both' mode). It
    # fills the *_ALT recommendations and continues the phase as a blue
    # sub-header instead of announcing a new PHASE header.
    local is_secondary=0
    if [ -n "$SCAN_MODE" ] && [ "$SCAN_MODE" = "$ALT_MODE" ]; then is_secondary=1; fi
    # Staged workers scan ('both' mode): stage 1/2 = primary curve, stage 2/2
    # = secondary curve. Single-cache mode and the readers phase stay
    # single-stage — no counter anywhere.
    local stage_total=1
    if [ "$dim" = "workers" ] && [ "$CACHE_MODE" = "both" ]; then
        stage_total=2
    fi

    if [ "$dim" = "readers" ]; then
        max_n=$MAX_READERS
        label="readers"
        if [ -n "$curve_label" ]; then
            hdr "PHASE ${phase}: Finding optimal readers (${curve_label})"
        else
            hdr "PHASE ${phase}: Finding optimal readers"
        fi
        log "Using $fixed verify workers as the fixed baseline for reader testing."
    elif [ "$is_secondary" -eq 1 ]; then
        # Continuation of the same phase — a blue sub-header, never a second
        # "PHASE" header, so the scan reads as one continuing flow.
        max_n=$(clamp_threads "$(get_logical_cores)")
        label="workers"
        cont_hdr "Phase ${phase} (continued): Finding optimal workers (${curve_label}, using $fixed readers) [stage 2/2]"
        log "Testing workers from 1 to $max_n (min of logical cores and the PBS limit ${MAX_THREADS})."
    else
        max_n=$(clamp_threads "$(get_logical_cores)")
        label="workers"
        if [ "$stage_total" -eq 2 ]; then
            hdr "PHASE ${phase}: Finding optimal workers (${curve_label}, using $fixed readers) [stage 1/2]"
        elif [ -n "$curve_label" ]; then
            hdr "PHASE ${phase}: Finding optimal workers (${curve_label}, using $fixed readers)"
        else
            hdr "PHASE ${phase}: Finding optimal workers (using $fixed readers)"
        fi
        log "Testing workers from 1 to $max_n (min of logical cores and the PBS limit ${MAX_THREADS})."
    fi

    local n rt vt gain mode f ms mt all_dropped peak rec alt_rec rec_curve pw pri_sp alt_sp plateau_stop=0 others_active other
    local fail_count=0 last_n=0
    local blk alerts any_alert bi
    local -a step_blk=() step_alert=()
    local -a modes=()
    declare -A best_sp best_tm drop_cnt peak_sp peak_n
    MODE_DONE=()          # each scan starts fresh (phase 1 and phase 2 are independent)
    if [ -n "$SCAN_MODE" ]; then
        modes=("$SCAN_MODE")
    else
        case "$CACHE_MODE" in
            warm) modes=("warm") ;;
            both) modes=("cold" "warm") ;;
            *)    modes=("cold") ;;
        esac
    fi

    for n in $(seq 1 "$max_n"); do
        if [ "$dim" = "readers" ]; then
            rt=$n; vt=$fixed
            sub_hdr "Testing readers=$n"
        else
            rt=$fixed; vt=$n
            sub_hdr "Testing workers=$n (readers=$fixed)"
        fi
        if ! run_verify_step "$rt" "$vt"; then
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
        # Tolerance gate, per curve: a step is progress only if it beats the
        # accepted best by MORE than TOLERANCE_PCT; gains at or below the
        # tolerance (including zero) are drops toward the plateau counters.
        # Each curve's comparison block (result line, then its drops) is
        # buffered first and flushed below: a blank line after the median
        # lines is printed before the first block, and a blank line between
        # the stacked cold/warm blocks appears only when at least one block
        # carries alert lines (drops/plateau) — purely positive blocks stay
        # glued together.
        step_blk=()
        step_alert=()
        any_alert=0
        for mode in "${modes[@]}"; do
            # A plateaued curve is frozen: its last measurement stays on disk,
            # so re-judging it every step would only repeat drop lines.
            [ -n "${MODE_DONE[$mode]:-}" ] && continue
            f="${OUTPUT_DIR}/rt${rt}_vt${vt}_${mode}_speed"
            [ -f "$f" ] || continue
            read -r ms _ mt _ _ _ < "$f"
            # Raw peak, updated WITHOUT the tolerance gate: the 98%
            # recommendation threshold is computed from it, so a small
            # overshoot above the accepted best still raises the peak.
            # (The gate itself only guards best/drops/plateau — see below.)
            if [ -z "${peak_sp[$mode]:-}" ] || awk -v a="${peak_sp[$mode]}" -v b="$ms" 'BEGIN{ exit !(b > a) }'; then
                peak_sp[$mode]=$ms
                peak_n[$mode]=$n
            fi
            if [ -z "${best_sp[$mode]:-}" ]; then
                # First point of this curve — it seeds the best; no drop yet.
                best_sp[$mode]=$ms
                best_tm[$mode]=$mt
                continue
            fi
            gain=$(awk -v a="${best_sp[$mode]}" -v b="$ms" 'BEGIN{ if(a>0) printf "%.2f", (b-a)/a*100; else print 0 }')

            # This step vs the best so far, per cache mode (no block header —
            # the comparison line is self-explanatory and repeats every step).
            blk="$(run_results_line "$mode" "$ms" "${best_sp[$mode]}" "$mt" "${best_tm[$mode]}")"
            blk+=$'\n'
            alerts=0

            if awk -v g="$gain" -v t="$TOLERANCE_PCT" 'BEGIN{ exit !(g > t) }'; then
                # Real progress: the new speed becomes the accepted best.
                best_sp[$mode]=$ms
                drop_cnt[$mode]=0
            else
                drop_cnt[$mode]=$(( ${drop_cnt[$mode]:-0} + 1 ))
                alerts=1
                # The mode label carries its curve colour on every alert line.
                # Drops 1-2 of 3: yellow marker, plain text. The third drop IS
                # the plateau — one merged line (red [!] marker, bold white
                # text; red text read as "everything broke") combining the
                # drop details with the plateau outcome.
                if [ "${drop_cnt[$mode]}" -lt 3 ]; then
                    blk+="$(echo -e "\033[1;33m[!]\033[0m $(mode_color "$mode")[${mode}]\033[0m drop ${drop_cnt[$mode]}/3: ${gain}% vs gated-best (tolerance ${TOLERANCE_PCT}%)")"$'\n'
                else
                    # Plateau reached: this curve is frozen (MODE_DONE). When
                    # every other measured curve is done too, the whole scan
                    # stops here; otherwise only this curve is skipped going
                    # forward.
                    MODE_DONE[$mode]=1
                    others_active=0
                    for other in "${modes[@]}"; do
                        if [ -n "${best_sp[$other]:-}" ] && [ "${drop_cnt[$other]:-0}" -lt 3 ]; then
                            others_active=1
                        fi
                    done
                    if [ "$others_active" -eq 1 ]; then
                        blk+="$(echo -e "\033[1;31m[!]\033[0m $(mode_color "$mode")[${mode}]\033[0m \033[1;37mplateau reached — 3/3 drops: ${gain}% vs gated-best (tolerance ${TOLERANCE_PCT}%). Not re-measured in further steps\033[0m")"$'\n'
                    else
                        blk+="$(echo -e "\033[1;31m[!]\033[0m $(mode_color "$mode")[${mode}]\033[0m \033[1;37mplateau reached — 3/3 drops: ${gain}% vs gated-best (tolerance ${TOLERANCE_PCT}%). Stopping ${label} testing\033[0m")"$'\n'
                    fi
                fi
            fi
            if [ -z "${best_tm[$mode]:-}" ] || awk -v b="${best_tm[$mode]}" -v a="$mt" 'BEGIN{ exit !(a < b) }'; then
                best_tm[$mode]=$mt
            fi
            step_blk+=("$blk")
            step_alert+=("$alerts")
            if [ "$alerts" -eq 1 ]; then any_alert=1; fi
        done

        # Flush the buffered blocks: one blank line after the median lines
        # (before the first block), then the blocks; between two blocks a
        # blank line appears only when any block carried alert lines.
        if [ "${#step_blk[@]}" -gt 0 ]; then
            echo ""
            bi=0
            for blk in "${step_blk[@]}"; do
                if [ "$bi" -gt 0 ] && [ "$any_alert" -eq 1 ]; then
                    echo ""
                fi
                printf '%s' "$blk"
                bi=$((bi + 1))
            done
        fi

        # Plateau stop: every curve that produced data must show 3 consecutive
        # drops. In 'both' mode the scan only ends when ALL curves plateaued;
        # the last curve's plateau line already announced the stop.
        all_dropped=1
        for mode in "${modes[@]}"; do
            if [ -n "${best_sp[$mode]:-}" ] && [ "${drop_cnt[$mode]:-0}" -lt 3 ]; then
                all_dropped=0
            fi
        done
        if [ "$all_dropped" -eq 1 ]; then
            plateau_stop=1
            break
        fi
    done

    # Recommendation per curve: the smallest value reaching THRESHOLD_PCT of
    # that curve's RAW peak — maximum speed at the minimal thread count. The
    # threshold uses the raw observed maximum (no tolerance gate): a small
    # overshoot above the accepted best still raises the peak.
    # Write target: a scan of the SECONDARY curve (SCAN_MODE=$ALT_MODE) fills
    # the *_ALT recommendations; every other scan (the primary workers scan,
    # the joint readers scan) fills the primary REC_READERS/REC_WORKERS.
    rec_curve=$PRIMARY_MODE
    [ -n "$SCAN_MODE" ] && rec_curve=$SCAN_MODE
    peak="${peak_sp[$rec_curve]:-0}"
    rec=$(rec_for_mode "$dim" "$fixed" "$rec_curve" "$last_n" "$peak")
    if [ "$dim" = "readers" ]; then
        if [ "$is_secondary" -eq 1 ]; then REC_READERS_ALT=$rec; else REC_READERS=$rec; fi
    else
        if [ "$is_secondary" -eq 1 ]; then REC_WORKERS_ALT=$rec; else REC_WORKERS=$rec; fi
    fi

    # Phase summary. A blank line separates the summary from the per-step
    # lines; rec_note() adds another blank line before the footnote. The
    # result line shows the measured speed AT the
    # recommended value (what you actually get, not the raw peak); a footnote
    # explains the THRESHOLD_PCT-of-peak rule and where each curve's raw peak
    # was observed. Single-curve scan: curve name in the header, one line.
    # Full 'both'-mode scan (the readers phase): "(main: X)" header, both
    # curves stacked with their speeds starting at one column. Full
    # single-cache scan: plain header, one line.
    if [ -n "$SCAN_MODE" ]; then
        # Staged workers scan ('both' mode): the primary curve's summary closes
        # stage 1, not the phase — the secondary curve still scans; the
        # secondary summary is the real phase completion.
        if [ "$stage_total" -eq 2 ] && [ "$is_secondary" -eq 0 ]; then
            done_hdr "Phase ${phase}, stage 1 complete (${SCAN_MODE} curve). Recommended ${label}:"
        else
            done_hdr "Phase ${phase} complete (${SCAN_MODE} curve). Recommended ${label}:"
        fi
        pri_sp=$(rec_speed "$dim" "$fixed" "$rec_curve" "$rec")
        phase_result_line "$rec_curve" "$rec" "$pri_sp" "${#pri_sp}"
        rec_note "$label" "$rec_curve" "$peak" "${peak_n[$rec_curve]:-0}"
    elif [ "$CACHE_MODE" = "both" ]; then
        alt_rec=$(rec_for_mode "$dim" "$fixed" "$ALT_MODE" "$last_n" "${peak_sp[$ALT_MODE]:-0}")
        if [ "$dim" = "readers" ]; then REC_READERS_ALT=$alt_rec; else REC_WORKERS_ALT=$alt_rec; fi
        pri_sp=$(rec_speed "$dim" "$fixed" "$PRIMARY_MODE" "$rec")
        alt_sp=$(rec_speed "$dim" "$fixed" "$ALT_MODE" "$alt_rec")
        pw=${#pri_sp}
        [ "${#alt_sp}" -gt "$pw" ] && pw=${#alt_sp}
        done_hdr "Phase ${phase} complete. Recommended ${label} (main: ${PRIMARY_MODE}):"
        phase_result_line "$PRIMARY_MODE" "$rec" "$pri_sp" "$pw"
        phase_result_line "$ALT_MODE" "$alt_rec" "$alt_sp" "$pw"
        rec_note "$label" "$PRIMARY_MODE" "${peak_sp[$PRIMARY_MODE]:-0}" "${peak_n[$PRIMARY_MODE]:-0}" \
            "$ALT_MODE" "${peak_sp[$ALT_MODE]:-0}" "${peak_n[$ALT_MODE]:-0}"
    else
        done_hdr "Phase ${phase} complete. Recommended ${label}:"
        pri_sp=$(rec_speed "$dim" "$fixed" "$rec_curve" "$rec")
        phase_result_line "$rec_curve" "$rec" "$pri_sp" "${#pri_sp}"
        rec_note "$label" "$rec_curve" "$peak" "${peak_n[$rec_curve]:-0}"
    fi

    # Informational decode saturation scan (opt-in via --decode-scan; warm
    # workers scans only): the read curve plateaued, but decode throughput
    # may still grow — continue the warm series past the plateau and track the
    # RAW decode peak. Purely informational: the recommendation above is final
    # and unaffected; the result becomes the "decode saturation" row of the
    # FINAL RECOMMENDATION table.
    if [ "${DECODE_SCAN:-0}" -eq 1 ] && [ "$dim" = "workers" ] && [ "$SCAN_MODE" = "warm" ] && [ "$plateau_stop" -eq 1 ] && [ "$last_n" -ge 1 ]; then
        info_decode_scan "$fixed" "$last_n" "$max_n"
    fi

    if [ "$PROBE_OVERSUBSCRIPTION" -eq 1 ]; then
        if [ "$dim" = "readers" ]; then
            probe_oversubscription "readers" "$rec" 0 "$fixed"
        else
            probe_oversubscription "workers" "$rec" "$fixed" 0
        fi
    fi
}

# ============================================================
# INFORMATIONAL DECODE SCAN (warm workers scans only)
# ============================================================
# The read curve plateaued, but decode throughput may still grow with more
# workers. This informational follow-up continues the warm workers series past
# the plateau and tracks the RAW decode median peak (no tolerance gate):
#   - the peak is seeded from the steps already measured (1..last);
#   - each continued step either sets a new raw peak (counter resets) or does
#     not (counter increments); missing/failed data counts as "no new peak";
#   - the scan stops when the decode median sets no new raw peak 3 steps in a
#     row, or after max_n.
# The raw READ median peak is tracked alongside (same seed/continuation rule)
# and reported as an extra line when the continuation sets a new one PAST the
# plateau — the read recommendation is unaffected either way.
# The result is printed as a separate informational block and does NOT affect
# the read recommendation (which was computed before this function runs).
# $1: fixed readers  $2: last measured workers (the plateau step)  $3: max workers
info_decode_scan() {
    local fixed=$1 start=$2 max_n=$3
    local n f dn rmed peak_dn=0 peak_n=0 nopk=0
    local read_peak=0 read_peak_n=0

    # Seed the raw decode and read peaks from the steps already measured.
    for n in $(seq 1 "$start"); do
        f="${OUTPUT_DIR}/rt${fixed}_vt${n}_warm_speed"
        [ -f "$f" ] || continue
        read -r rmed dn _ _ _ _ < "$f"
        if awk -v a="$read_peak" -v b="$rmed" 'BEGIN{ exit !(b > a) }'; then
            read_peak=$rmed; read_peak_n=$n
        fi
        if awk -v a="$peak_dn" -v b="$dn" 'BEGIN{ exit !(b > a) }'; then
            peak_dn=$dn; peak_n=$n
        fi
    done

    # Continue past the plateau, tracking the raw decode peak.
    for n in $(seq "$((start + 1))" "$max_n"); do
        sub_hdr "Testing workers=$n (informational decode scan)"
        run_mode_series "$fixed" "$n" "warm" || true
        f="${OUTPUT_DIR}/rt${fixed}_vt${n}_warm_speed"
        if [ ! -f "$f" ]; then
            nopk=$((nopk + 1))
        else
            read -r rmed dn _ _ _ _ < "$f"
            if awk -v a="$read_peak" -v b="$rmed" 'BEGIN{ exit !(b > a) }'; then
                read_peak=$rmed; read_peak_n=$n
            fi
            if awk -v a="$peak_dn" -v b="$dn" 'BEGIN{ exit !(b > a) }'; then
                peak_dn=$dn; peak_n=$n; nopk=0
            else
                nopk=$((nopk + 1))
            fi
        fi
        if [ "$nopk" -ge 3 ]; then
            break
        fi
    done

    if [ -z "$peak_dn" ] || ! awk -v a="$peak_dn" 'BEGIN{ exit !(a > 0) }'; then
        warn "informational decode scan found no usable decode data"
        return 0
    fi
    # [i]-style informational block (the same treatment as the phase
    # footnote): white bold [i] marker, message on the first line, the
    # parenthesised details indented underneath; a blank line separates the
    # block from the scan output.
    echo ""
    printf '\033[1;37m[i]\033[0m decode saturation (warm)\n'
    printf '    (decode: %s MiB/s peak, stops growing at workers=%s)\n' "$peak_dn" "$peak_n"
    # Extra detail line: a new raw READ peak found past the read plateau
    # (printed only in that case — otherwise the phase footnote already
    # names the read peak). The recommendation is unaffected.
    if [ "$read_peak_n" -gt "$start" ]; then
        printf '    (read: %s MiB/s peak at workers=%s — past the plateau, the recommendation is unaffected)\n' "$read_peak" "$read_peak_n"
    fi
    # Keep the result for the "decode saturation" row near FINAL RECOMMENDATION.
    DECODE_PEAK=$peak_dn
    DECODE_PEAK_N=$peak_n
}

# ============================================================
# FINAL OUTPUT
# ============================================================
# Bordered table of the final recommendations, centered under its heading:
# one row per curve — the mode label in the mode color and the thread counts
# right-aligned (bold cyan). A horizontal rule separates every data row. A row
# may carry a fourth "|plain" field: its label then renders plain white — used
# for the informational "decode saturation" row (not a cache curve; its
# Workers value is the number of workers where the decode curve stops growing,
# shown as a dash under Readers). A label may carry a second line via a
# literal "\n" escape ("decode\nsaturation"): the first line holds the row
# values, the second line gets empty value cells so the grid stays aligned; the
# width covers the longer of the two lines. Column widths adapt to the
# content; the table is never indented less than flush left (when the heading
# is shorter than the table). Mode labels may carry a suffix (e.g. "warm
# (main)") — the color is taken from the first word.
# $1: heading text (without the "[---] " marker); rest: rows "label|readers|workers[|plain]"
print_rec_table() {
    local head=$1; shift
    local -a rows=("$@")
    local r label rd vt style l1 l2 m_curve=5 m_rd=7 m_vt=7
    for r in "${rows[@]}"; do
        label=${r%%|*}; r=${r#*|}; rd=${r%%|*}; r=${r#*|}
        case "$r" in *|*) vt=${r%%|*} ;; *) vt=$r ;; esac
        # Expand a "\n" escape into a real second label line, then measure
        # both lines for the column width.
        label=${label//\\n/$'\n'}
        l1=${label%%$'\n'*}; l2=""
        case "$label" in *$'\n'*) l2=${label#*$'\n'} ;; esac
        [ "${#l1}" -gt "$m_curve" ] && m_curve=${#l1}
        [ "${#l2}" -gt "$m_curve" ] && m_curve=${#l2}
        [ "${#rd}" -gt $((m_rd - 2)) ] && m_rd=${#rd}
        [ "${#vt}" -gt $((m_vt - 2)) ] && m_vt=${#vt}
    done
    local w_curve=$((m_curve + 2)) w_rd=$((m_rd + 2)) w_vt=$((m_vt + 2))
    local dc dr dv
    printf -v dc '─%.0s' $(seq 1 "$w_curve")
    printf -v dr '─%.0s' $(seq 1 "$w_rd")
    printf -v dv '─%.0s' $(seq 1 "$w_vt")

    # Center under the "[---] <heading>" line; never less than flush left.
    local indent=$(( (${#head} + 6 - (w_curve + w_rd + w_vt + 4)) / 2 ))
    [ "$indent" -lt 0 ] && indent=0
    local pad=""
    [ "$indent" -gt 0 ] && printf -v pad '%*s' "$indent" ''

    echo "${pad}┌${dc}┬${dr}┬${dv}┐"
    echo "${pad}│ $(printf '%-*s' $((w_curve - 2)) 'Curve') │ $(printf '%*s' $((w_rd - 2)) 'Readers') │ $(printf '%*s' $((w_vt - 2)) 'Workers') │"
    echo "${pad}├${dc}┼${dr}┼${dv}┤"
    local i=0 lc l1 l2
    for r in "${rows[@]}"; do
        label=${r%%|*}; r=${r#*|}; rd=${r%%|*}; r=${r#*|}
        case "$r" in *|*) style=${r#*|}; vt=${r%%|*} ;; *) style=""; vt=$r ;; esac
        # Expand a "\n" escape into a real second label line: the first line
        # holds the row values, the second line gets empty value cells so the
        # grid stays aligned.
        label=${label//\\n/$'\n'}
        l1=${label%%$'\n'*}; l2=""
        case "$label" in *$'\n'*) l2=${label#*$'\n'} ;; esac
        # "plain" rows (decode saturation) keep an uncolored label; curve rows
        # use the mode color taken from the first word of the label.
        if [ "$style" = "plain" ]; then
            lc=""
        else
            lc="$(mode_color "${l1%% *}")"
        fi
        echo -e "${pad}│ ${lc}${l1}\033[0m$(printf '%*s' $((w_curve - 2 - ${#l1})) '') │ \033[1;36m$(printf '%*s' $((w_rd - 2)) "$rd")\033[0m │ \033[1;36m$(printf '%*s' $((w_vt - 2)) "$vt")\033[0m │"
        if [ -n "$l2" ]; then
            echo -e "${pad}│ ${lc}${l2}\033[0m$(printf '%*s' $((w_curve - 2 - ${#l2})) '') │ $(printf '%*s' $((w_rd - 2)) '') │ $(printf '%*s' $((w_vt - 2)) '') │"
        fi
        i=$((i + 1))
        if [ "$i" -lt "${#rows[@]}" ]; then
            echo "${pad}├${dc}┼${dr}┼${dv}┤"
        fi
    done
    echo "${pad}└${dc}┴${dr}┴${dv}┘"
}

# [i] footnote printed under the FINAL RECOMMENDATION table when the
# decode scan produced data: the "decode saturation" row is reference
# information only and never feeds the recommendation. Same [i] treatment
# as the phase-summary footnotes: white bold marker, plain text.
print_decode_note() {
    if [ -n "${DECODE_PEAK:-}" ] && awk -v p="${DECODE_PEAK}" 'BEGIN{ exit !(p > 0) }'; then
        printf '\033[1;37m[i]\033[0m decode saturation is informational only — it does not affect the recommendation\n'
        echo ""
    fi
    return 0
}

# Print the proxmox-backup-manager command that applies the recommended thread
# counts, preserving all other options of the current tuning string.
# $1: readers  $2: workers  $3: current tuning (empty when none is set)
print_tuning_command() {
    local rd=$1 vt=$2 cur=$3 tuning_cmd
    if [ -n "$cur" ]; then
        tuning_cmd=$(merge_tuning "$cur" "$rd" "$vt")
    else
        tuning_cmd="default-verification-readers=${rd},default-verification-workers=${vt}"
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

    # Every workers scan runs per-curve: the primary curve is scanned here at
    # the primary readers. In 'both' mode this measures ONLY the primary curve
    # — no redundant runs of the secondary curve at the wrong readers; the
    # secondary curve gets its own workers scan below, at its own readers.
    scan_dimension workers "$REC_READERS" 2 "$PRIMARY_MODE"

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

    # 'both' mode: the secondary curve gets its OWN workers scan at its own
    # readers. Measuring its workers at the primary readers would mix two
    # different bases and the secondary pair (readers, workers) would be
    # internally inconsistent (e.g. cold: readers=6 from its own scan,
    # workers=2 measured at readers=2).
    if [ "$CACHE_MODE" = "both" ]; then
        if [ "$REC_READERS_ALT" -gt 0 ]; then
            scan_dimension workers "$REC_READERS_ALT" 2 "$ALT_MODE"
        else
            warn "no ${ALT_MODE} readers data — skipping its workers scan (the ${ALT_MODE} block will be filtered out below)"
        fi
    fi

    # Final recommendations: one bordered table (both curves in 'both' mode,
    # the single curve otherwise), then the apply commands. The --tuning note
    # and the current tuning string are printed once, before the commands.
    local cur=""
    cur=$(proxmox-backup-debug api get "/config/datastore/${DATASTORE}" --output-format json 2>/dev/null \
        | jq -r '.tuning // empty' 2>/dev/null || true)

    # Table rows: the main curve first, the secondary curve in 'both' mode,
    # and — when the informational decode scan ran — a plain two-line
    # "decode / saturation" row (dash under Readers; the Workers value
    # is where the decode curve stops growing). Its [i] footnote is
    # printed right below the table.
    local main_label="${PRIMARY_MODE}"
    if [ "$CACHE_MODE" = "both" ]; then
        main_label="${PRIMARY_MODE} (main)"
    fi
    local -a trows=()
    trows+=("${main_label}|${REC_READERS}|${REC_WORKERS}")
    local show_alt=0
    if [ "$CACHE_MODE" = "both" ]; then
        if [ "$REC_READERS_ALT" -gt 0 ] && [ "$REC_WORKERS_ALT" -gt 0 ]; then
            show_alt=1
            trows+=("${ALT_MODE}|${REC_READERS_ALT}|${REC_WORKERS_ALT}")
        else
            warn "no usable ${ALT_MODE} data — its row and apply command are skipped"
        fi
    fi
    if [ -n "${DECODE_PEAK:-}" ] && awk -v p="${DECODE_PEAK}" 'BEGIN{ exit !(p > 0) }'; then
        trows+=("decode\nsaturation|-|${DECODE_PEAK_N}|plain")
    fi

    if [ "$CACHE_MODE" = "both" ]; then
        hdr "FINAL RECOMMENDATION (main curve: ${PRIMARY_MODE})"
        print_rec_table "FINAL RECOMMENDATION (main curve: ${PRIMARY_MODE})" "${trows[@]}"
    else
        hdr "FINAL RECOMMENDATION"
        print_rec_table "FINAL RECOMMENDATION" "${trows[@]}"
    fi
    echo ""

    # [i] footnote for the "decode saturation" row (no-op when the
    # decode scan did not run or found no usable data).
    print_decode_note

    if [ -n "$cur" ]; then
        warn "--tuning replaces the whole tuning string; the commands below preserve your other options"
        log "current datastore tuning: '$cur'"
        echo ""
    fi

    if [ "$CACHE_MODE" = "both" ]; then
        echo -e "\033[1;32m[+]\033[0m ${PRIMARY_MODE^} settings (main recommendation):"
        print_tuning_command "$REC_READERS" "$REC_WORKERS" "$cur"
        echo ""
        if [ "$show_alt" -eq 1 ]; then
            echo -e "\033[1;32m[+]\033[0m ${ALT_MODE^} settings:"
            print_tuning_command "$REC_READERS_ALT" "$REC_WORKERS_ALT" "$cur"
            echo ""
        fi
        log "Real verify jobs often run partially warm, so production speeds can exceed the cold benchmark."
    else
        echo -e "\033[1;32m[+]\033[0m Settings to apply:"
        print_tuning_command "$REC_READERS" "$REC_WORKERS" "$cur"
        echo ""
    fi

    log "Logs are available in $OUTPUT_DIR"
    log "done"
}

main "$@"