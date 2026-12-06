#!/bin/bash
# ==============================================================================
# pbs-verify-tune.sh
# Tune verification threads for Proxmox Backup Server (PBS).
#
# This script automates the process of finding the optimal number of read
# and verify threads for your specific hardware by running adaptive tests.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/pbs-verify-tune.conf"
EXAMPLE_CONFIG="${SCRIPT_DIR}/pbs-verify-tune.conf.example"
OUTPUT_DIR="/tmp/pbs-verify-tune"
THRESHOLD_PCT=98

# Global variables to store final recommendations
REC_READERS="0"
REC_WORKERS="0"

# ============================================================
# HELPERS
# ============================================================
log()     { echo -e "\033[1;32m[+]\033[0m $*"; }
warn()    { echo -e "\033[1;33m[!]\033[0m $*"; }
err()     { echo -e "\033[1;31m[x]\033[0m $*" >&2; }
hdr()     { echo -e "\n\033[1;35m[---]\033[0m \033[1;37m$*\033[0m"; }
sub_hdr() { echo -e "\n\033[1;34m[-]\033[0m \033[1;36m$*\033[0m"; }

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo "Options:"
    echo "  --check-only    Validate configuration and dependencies without running tests"
    echo "  --help          Show this help message"
    exit 0
}

get_physical_cores() {
    local cores=0
    if [ -f /proc/cpuinfo ]; then
        cores=$(awk -F: '/^physical id/ { phys=$2 } /^core id/ { print phys "-" $2 }' /proc/cpuinfo | sort -u | wc -l)
    fi
    if [ -z "$cores" ] || [ "$cores" -eq 0 ]; then cores=$(nproc); fi
    echo "$cores"
}

get_logical_cores() {
    nproc
}

run_with_spinner() {
    local msg="$1"; shift
    local logfile="$1"; shift
    "$@" > "$logfile" 2>&1 &
    local pid=$!

    local spin='-\|/'
    local i=0
    printf "%s " "$msg"
    while kill -0 $pid 2>/dev/null; do
        i=$(( (i+1) %4 ))
        printf "\b%s" "${spin:$i:1}"
        sleep 1
    done
    printf "\b \n"

    wait $pid
    local exit_code=$?
    if [ $exit_code -ne 0 ]; then
        err "Command failed (exit $exit_code). See log: $logfile"
        tail -n 5 "$logfile" | sed 's/^/    /' >&2
        return $exit_code
    fi
    return 0
}

# ============================================================
# INIT & LOAD CONFIG
# ============================================================
for arg in "$@"; do
    if [ "$arg" = "--help" ] || [ "$arg" = "-h" ]; then usage; fi
done

if [ ! -f "$CONFIG_FILE" ]; then
    err "Config file not found: $CONFIG_FILE"
    if [ -f "$EXAMPLE_CONFIG" ]; then
        warn "Creating a template config for you..."
        cp "$EXAMPLE_CONFIG" "$CONFIG_FILE"
        log "Please edit '$CONFIG_FILE' with your PBS credentials and snapshot ID, then re-run."
    else
        err "Example config '$EXAMPLE_CONFIG' is missing from the repository!"
    fi
    exit 1
fi

mkdir -p "$OUTPUT_DIR"
rm -f "${OUTPUT_DIR}"/*_speed

# shellcheck source=pbs-verify-tune.conf
source "$CONFIG_FILE"

RUNS_PER_STEP="${RUNS_PER_STEP:-5}"
MAX_READERS="${MAX_READERS:-32}"

# Export password for proxmox-backup tools
export PBS_PASSWORD="${PBS_PASSWORD:-}"
if [ -n "${PBS_FINGERPRINT:-}" ]; then export PBS_FINGERPRINT; fi

PBS_USER="${PBS_USER:-root@pam}"
if [ -n "${PBS_TOKEN_NAME:-}" ]; then
    REPO_STR="${PBS_USER}!${PBS_TOKEN_NAME}@localhost:${DATASTORE}"
else
    REPO_STR="${PBS_USER}@localhost:${DATASTORE}"
fi

# ============================================================
# CHECKS
# ============================================================
check_all() {
    local ok=1
    [ "$EUID" -eq 0 ] || { err "must run as root"; ok=0; }

    local missing=()
    for c in proxmox-backup-client proxmox-backup-manager proxmox-backup-debug iostat vmstat jq; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        err "missing commands: ${missing[*]}"
        echo "  Install with: apt update && apt install -y sysstat jq"
        ok=0
    fi

    [ -n "${DATASTORE:-}" ]   || { err "DATASTORE is empty in config";   ok=0; }
    [ -n "${SNAPSHOT_ID:-}" ] || { err "SNAPSHOT_ID is empty in config"; ok=0; }
    
    # Prevent interactive password prompt deadlock in background tasks
    if [ -z "${PBS_PASSWORD:-}" ]; then
        err "PBS_PASSWORD is empty in config."
        err "The script runs in the background and cannot prompt for a password interactively."
        err "Please set PBS_PASSWORD (either your user password or API token secret) in the config."
        ok=0
    fi

    [ "$ok" -eq 0 ] && { echo >&2; err "checks failed"; return 1; }
    log "all checks passed. Runs per step: $RUNS_PER_STEP"
}

# ============================================================
# CORE RUNNER (Averaged over configured runs)
# ============================================================
run_verify_step() {
    local rt=$1
    local vt=$2
    local prefix="${OUTPUT_DIR}/rt${rt}_vt${vt}"

    local stype="${SNAPSHOT_ID%%/*}"
    local rest="${SNAPSHOT_ID#*/}"
    local sid="${rest%%/*}"
    local stime="${rest#*/}"

    local stimestamp
    stimestamp=$(date -u -d "$stime" +%s 2>/dev/null) || { err "cannot parse time: $stime"; return 1; }

    local total_speed="0"
    local valid_runs=0
    local endpoint="/admin/datastore/${DATASTORE}/verify"
    local cmd=(proxmox-backup-debug api create "$endpoint" \
        --backup-type "$stype" \
        --backup-id "$sid" \
        --backup-time "$stimestamp" \
        --read-threads "$rt" \
        --verify-threads "$vt" \
        --ignore-verified false)

    for i in $(seq 1 "$RUNS_PER_STEP"); do
        local vlog="${prefix}_verify_${i}.log"
        local ilog="${prefix}_iostat_${i}.log"

        iostat -xz 2 > "$ilog" 2>&1 & local ios_pid=$!

        run_with_spinner "    Run $i/$RUNS_PER_STEP (R:$rt, V:$vt)..." "$vlog" "${cmd[@]}" || true

        kill $ios_pid 2>/dev/null || true
        wait $ios_pid 2>/dev/null || true

        local speed
        speed=$(grep -oP 'speed \K[0-9.]+' "$vlog" | tail -n 1 || true)
        
        if [ -n "$speed" ] && [ "$speed" != "0" ]; then
            total_speed=$(awk -v t="$total_speed" -v s="$speed" 'BEGIN{printf "%.2f", t+s}')
            valid_runs=$((valid_runs + 1))
            printf '      speed: %s MiB/s\n' "$speed"
        else
            warn "      run failed or speed not found"
        fi
    done

    local avg_speed="0"
    if [ "$valid_runs" -gt 0 ]; then
        avg_speed=$(awk -v t="$total_speed" -v n="$valid_runs" 'BEGIN{printf "%.2f", t/n}')
    fi

    echo "$avg_speed" > "${prefix}_speed"
    echo -e "    -> Average speed: \033[1;32m$avg_speed MiB/s\033[0m"
}

# ============================================================
# PHASE 1: FIND OPTIMAL READERS
# ============================================================
find_optimal_readers() {
    hdr "PHASE 1: Finding optimal readers"
    log "Using $(get_physical_cores) workers as baseline for reader testing."

    local prev_bw="0" rt bw gain
    local drop_count=0
    local last_rt=0
    local max_speed="0"
    local best_rt="0"
    local phys_cores
    phys_cores=$(get_physical_cores)

    for rt in $(seq 1 "$MAX_READERS"); do
        sub_hdr "Testing readers=$rt"
        run_verify_step "$rt" "$phys_cores"
        last_rt=$rt

        bw=$(cat "${OUTPUT_DIR}/rt${rt}_vt${phys_cores}_speed")

        if awk -v p="$prev_bw" 'BEGIN{ exit !(p > 0) }'; then
            gain=$(awk -v a="$prev_bw" -v b="$bw" 'BEGIN{ if(a>0) printf "%.1f", (b-a)/a*100; else print 0 }')
            log "speed gain: ${gain}%"

            if awk -v g="$gain" 'BEGIN{ exit !(g < 1) }'; then
                drop_count=$((drop_count + 1))
                warn "performance drop (${drop_count}/3)"
            else
                drop_count=0
            fi

            if [ "$drop_count" -ge 3 ]; then
                warn "plateau detected — stopping reader testing"
                break
            fi
        fi
        prev_bw=$bw
    done

    for rt in $(seq 1 "$last_rt"); do
        if [ -f "${OUTPUT_DIR}/rt${rt}_vt${phys_cores}_speed" ]; then
            local s
            s=$(cat "${OUTPUT_DIR}/rt${rt}_vt${phys_cores}_speed")
            if awk -v a="$s" -v b="$max_speed" 'BEGIN{exit !(a>b)}'; then
                max_speed=$s
                best_rt=$rt
            fi
        fi
    done

    local threshold
    threshold=$(awk -v m="$max_speed" -v p="$THRESHOLD_PCT" 'BEGIN{printf "%.2f", m*(p/100)}')
    local rec_rt="0"
    
    for rt in $(seq 1 "$last_rt"); do
        if [ -f "${OUTPUT_DIR}/rt${rt}_vt${phys_cores}_speed" ]; then
            local s
            s=$(cat "${OUTPUT_DIR}/rt${rt}_vt${phys_cores}_speed")
            if awk -v a="$s" -v t="$threshold" 'BEGIN{exit !(a>=t)}'; then
                rec_rt=$rt
                break
            fi
        fi
    done

    REC_READERS=$rec_rt
    log "Phase 1 complete. Recommended readers: \033[1;36m$rec_rt\033[0m (Max speed: $max_speed MiB/s at $best_rt readers)"
}

# ============================================================
# PHASE 2: FIND OPTIMAL WORKERS
# ============================================================
find_optimal_workers() {
    local best_rt=$1
    hdr "PHASE 2: Finding optimal workers (using $best_rt readers)"
    
    local max_vt
    max_vt=$(get_logical_cores)
    log "Testing workers from 1 to $max_vt (logical cores)."

    local prev_bw="0" vt bw gain
    local drop_count=0
    local last_vt=0
    local max_speed="0"
    local best_vt="0"

    for vt in $(seq 1 "$max_vt"); do
        sub_hdr "Testing workers=$vt (readers=$best_rt)"
        run_verify_step "$best_rt" "$vt"
        last_vt=$vt

        bw=$(cat "${OUTPUT_DIR}/rt${best_rt}_vt${vt}_speed")

        if awk -v p="$prev_bw" 'BEGIN{ exit !(p > 0) }'; then
            gain=$(awk -v a="$prev_bw" -v b="$bw" 'BEGIN{ if(a>0) printf "%.1f", (b-a)/a*100; else print 0 }')
            log "speed gain: ${gain}%"

            if awk -v g="$gain" 'BEGIN{ exit !(g < 1) }'; then
                drop_count=$((drop_count + 1))
                warn "performance drop (${drop_count}/3)"
            else
                drop_count=0
            fi

            if [ "$drop_count" -ge 3 ]; then
                warn "plateau detected — stopping worker testing"
                break
            fi
        fi
        prev_bw=$bw
    done

    for vt in $(seq 1 "$last_vt"); do
        if [ -f "${OUTPUT_DIR}/rt${best_rt}_vt${vt}_speed" ]; then
            local s
            s=$(cat "${OUTPUT_DIR}/rt${best_rt}_vt${vt}_speed")
            if awk -v a="$s" -v b="$max_speed" 'BEGIN{exit !(a>b)}'; then
                max_speed=$s
                best_vt=$vt
            fi
        fi
    done

    local threshold
    threshold=$(awk -v m="$max_speed" -v p="$THRESHOLD_PCT" 'BEGIN{printf "%.2f", m*(p/100)}')
    local rec_vt="0"
    
    for vt in $(seq 1 "$last_vt"); do
        if [ -f "${OUTPUT_DIR}/rt${best_rt}_vt${vt}_speed" ]; then
            local s
            s=$(cat "${OUTPUT_DIR}/rt${best_rt}_vt${vt}_speed")
            if awk -v a="$s" -v t="$threshold" 'BEGIN{exit !(a>=t)}'; then
                rec_vt=$vt
                break
            fi
        fi
    done

    REC_WORKERS=$rec_vt
    log "Phase 2 complete. Recommended workers: \033[1;36m$rec_vt\033[0m (Max speed: $max_speed MiB/s at $best_vt workers)"
}

# ============================================================
# MAIN
# ============================================================
main() {
    check_all || exit 1
    
    if [ "${1:-}" = "--check-only" ]; then
        log "config is valid; re-run without --check-only to execute"
        exit 0
    fi

    find_optimal_readers
    
    if [ "$REC_READERS" -eq 0 ]; then REC_READERS=1; fi

    find_optimal_workers "$REC_READERS"
    
    if [ "$REC_WORKERS" -eq 0 ]; then REC_WORKERS=$(get_physical_cores); fi

    hdr "FINAL RECOMMENDATION"
    echo -e " Optimal Read Threads (Readers)  : \033[1;36m$REC_READERS\033[0m"
    echo -e " Optimal Verify Threads (Workers): \033[1;36m$REC_WORKERS\033[0m"
    echo ""
    echo -e "\033[1;32m[+]\033[0m To apply these settings in PBS, run:"
    echo -e "   proxmox-backup-manager datastore update ${DATASTORE} \\"
    echo -e "     --tuning default-verification-readers=${REC_READERS},default-verification-workers=${REC_WORKERS}"
    echo ""
    log "Logs are available in $OUTPUT_DIR"
    log "done"
}

main "$@"