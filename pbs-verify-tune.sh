#!/usr/bin/env bash
# ==============================================================================
# pbs-verify-tune.sh
# Tune verification threads for Proxmox Backup Server (PBS).
#
# This script automates the process of finding the optimal number of read
# and verify threads for your specific hardware by running adaptive tests.
# Uses Median (P50) for robust performance evaluation.
# Compares new results against the absolute peak to accurately detect plateaus.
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

export PBS_PASSWORD="${PBS_PASSWORD:-}"
PBS_USER="${PBS_USER:-root@pam}"
if [ -n "${PBS_TOKEN_NAME:-}" ]; then
    export PBS_API_TOKEN="${PBS_USER}!${PBS_TOKEN_NAME}"
fi

# ============================================================
# CHECKS
# ============================================================
check_all() {
    local ok=1
    [ "$EUID" -eq 0 ] || { err "must run as root (required for dropping caches)"; ok=0; }

    local missing=()
    for c in proxmox-backup-manager proxmox-backup-debug iostat vmstat jq; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        err "missing commands: ${missing[*]}"
        echo "  Install with: apt update && apt install -y sysstat jq"
        ok=0
    fi

    [ -n "${DATASTORE:-}" ]   || { err "DATASTORE is empty in config";   ok=0; }
    [ -n "${SNAPSHOT_ID:-}" ] || { err "SNAPSHOT_ID is empty in config"; ok=0; }
    
    if [ -z "${PBS_PASSWORD:-}" ] && [ -z "${PBS_TOKEN_NAME:-}" ]; then
        err "PBS_PASSWORD or PBS_TOKEN_NAME must be set in config."
        ok=0
    fi

    [ "$ok" -eq 0 ] && { echo >&2; err "checks failed"; return 1; }
    log "all checks passed. Runs per step: $RUNS_PER_STEP"
}

# ============================================================
# CORE RUNNER (Calculates Median and Min/Max for both Speed and Time)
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

    local endpoint="/admin/datastore/${DATASTORE}/verify"
    local ns_arg=()
    if [ -n "${NAMESPACE:-}" ]; then
        ns_arg=(--ns "$NAMESPACE")
    fi

    local speeds=()
    local times=()

    for i in $(seq 1 "$RUNS_PER_STEP"); do
        local vlog="${prefix}_verify_${i}.log"
        local ilog="${prefix}_iostat_${i}.log"
        
        # Drop caches to force physical disk reads
        sync && echo 3 > /proc/sys/vm/drop_caches

        # Start task (--ignore-verified false forces re-verification)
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
            err "Failed to start task. Check privileges and parameters."
            continue
        fi

        # Start iostat in background
        iostat -xz 2 > "$ilog" 2>&1 & local ios_pid=$!

        # Wait for completion
        local spin='-\|/'
        local spin_idx=0
        local task_state="running"
        local exit_status=""
        
        while true; do
            spin_idx=$(( (spin_idx+1) % 4 ))
            printf "\r    Run %d/%d (R:%d, V:%d)... %s " "$i" "$RUNS_PER_STEP" "$rt" "$vt" "${spin:$spin_idx:1}"
            
            local status_json
            status_json=$(proxmox-backup-debug api get "/nodes/localhost/tasks/${upid}/status" --output-format json 2>/dev/null || true)
            task_state=$(echo "$status_json" | jq -r '.status // "unknown"' 2>/dev/null || echo "unknown")
            exit_status=$(echo "$status_json" | jq -r '.exitstatus // "unknown"' 2>/dev/null || echo "unknown")
            
            if [[ "$task_state" == "stopped" ]]; then
                break
            fi
            sleep 1
        done
        
        printf "\r    Run %d/%d (R:%d, V:%d)... " "$i" "$RUNS_PER_STEP" "$rt" "$vt"

        if [[ "$exit_status" == "OK" ]] || [[ "$exit_status" == WARNINGS* ]]; then
            echo -e "\033[1;32mDONE\033[0m"
        else
            echo -e "\033[1;31mERROR ($exit_status)\033[0m"
        fi

        kill $ios_pid 2>/dev/null || true
        wait $ios_pid 2>/dev/null || true

        # Fetch task log and parse metrics
        proxmox-backup-manager task log "$upid" > "$vlog" 2>/dev/null || true
        
        local speed time_taken
        speed=$(grep -oP 'speed \K[0-9.]+' "$vlog" | tail -n 1 || true)
        time_taken=$(grep -oP 'in \K[0-9.]+(?= seconds)' "$vlog" | tail -n 1 || true)
        
        if [ -n "$speed" ] && [ "$speed" != "0" ] && [ -n "$time_taken" ]; then
            speeds+=("$speed")
            times+=("$time_taken")
            printf "      speed: %s MiB/s (Time: %s sec)\n" "$speed" "$time_taken"
        else
            warn "      speed or time not found in log!"
        fi
    done

    local median_speed="0" min_speed="0"
    local median_time="0" max_time="0"
    
    if [ ${#speeds[@]} -gt 0 ]; then
        local stats
        stats=$(printf "%s\n" "${speeds[@]}" | sort -n | awk '
            { a[NR]=$1 }
            END {
                min=a[1];
                if (NR%2==1) median=a[(NR+1)/2];
                else median=(a[NR/2]+a[NR/2+1])/2;
                printf "%.2f %.2f", median, min;
            }'
        )
        read -r median_speed min_speed <<< "$stats"
    fi

    if [ ${#times[@]} -gt 0 ]; then
        local tstats
        tstats=$(printf "%s\n" "${times[@]}" | sort -n | awk '
            { a[NR]=$1 }
            END {
                max=a[NR];
                if (NR%2==1) median=a[(NR+1)/2];
                else median=(a[NR/2]+a[NR/2+1])/2;
                printf "%.2f %.2f", median, max;
            }'
        )
        read -r median_time max_time <<< "$tstats"
    fi

    echo "$median_speed $min_speed $median_time $max_time" > "${prefix}_speed"
    
    echo -e "    -> Median speed: \033[1;32m$median_speed MiB/s\033[0m (Min: $min_speed MiB/s)"
    echo -e "    -> Median time:  \033[1;32m$median_time sec\033[0m (Max: $max_time sec)"
}

# ============================================================
# PHASE 1: FIND OPTIMAL READERS
# ============================================================
find_optimal_readers() {
    hdr "PHASE 1: Finding optimal readers"
    local phys_cores
    phys_cores=$(get_physical_cores)
    log "Using $phys_cores workers as baseline for reader testing."

    local max_bw="0" rt median min dummy1 dummy2
    local drop_count=0
    local last_rt=0

    for rt in $(seq 1 "$MAX_READERS"); do
        sub_hdr "Testing readers=$rt"
        run_verify_step "$rt" "$phys_cores" || break
        last_rt=$rt

        read -r median min dummy1 dummy2 < "${OUTPUT_DIR}/rt${rt}_vt${phys_cores}_speed"

        # Compare to max_bw (the absolute peak)
        if awk -v p="$max_bw" 'BEGIN{ exit !(p > 0) }'; then
            gain=$(awk -v a="$max_bw" -v b="$median" 'BEGIN{ if(a>0) printf "%.1f", (b-a)/a*100; else print 0 }')
            log "gain vs peak ($max_bw): ${gain}%"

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

        # Update max_bw if current is better
        if awk -v a="$median" -v b="$max_bw" 'BEGIN{exit !(a>b)}'; then
            max_bw=$median
        fi
    done

    local threshold
    threshold=$(awk -v m="$max_bw" -v p="$THRESHOLD_PCT" 'BEGIN{printf "%.2f", m*(p/100)}')
    local rec_rt="0"
    
    for rt in $(seq 1 "$last_rt"); do
        if [ -f "${OUTPUT_DIR}/rt${rt}_vt${phys_cores}_speed" ]; then
            local m
            m=$(awk '{print $1}' "${OUTPUT_DIR}/rt${rt}_vt${phys_cores}_speed")
            if awk -v a="$m" -v t="$threshold" 'BEGIN{exit !(a>=t)}'; then
                rec_rt=$rt
                break
            fi
        fi
    done

    REC_READERS=$rec_rt
    log "Phase 1 complete. Recommended readers: \033[1;36m$rec_rt\033[0m (Max median: $max_bw MiB/s)"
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

    local max_bw="0" vt median min dummy1 dummy2
    local drop_count=0
    local last_vt=0

    for vt in $(seq 1 "$max_vt"); do
        sub_hdr "Testing workers=$vt (readers=$best_rt)"
        run_verify_step "$best_rt" "$vt" || break
        last_vt=$vt

        read -r median min dummy1 dummy2 < "${OUTPUT_DIR}/rt${best_rt}_vt${vt}_speed"

        # Compare to max_bw (the absolute peak)
        if awk -v p="$max_bw" 'BEGIN{ exit !(p > 0) }'; then
            gain=$(awk -v a="$max_bw" -v b="$median" 'BEGIN{ if(a>0) printf "%.1f", (b-a)/a*100; else print 0 }')
            log "gain vs peak ($max_bw): ${gain}%"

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

        # Update max_bw if current is better
        if awk -v a="$median" -v b="$max_bw" 'BEGIN{exit !(a>b)}'; then
            max_bw=$median
        fi
    done

    local threshold
    threshold=$(awk -v m="$max_bw" -v p="$THRESHOLD_PCT" 'BEGIN{printf "%.2f", m*(p/100)}')
    local rec_vt="0"
    
    for vt in $(seq 1 "$last_vt"); do
        if [ -f "${OUTPUT_DIR}/rt${best_rt}_vt${vt}_speed" ]; then
            local m
            m=$(awk '{print $1}' "${OUTPUT_DIR}/rt${best_rt}_vt${vt}_speed")
            if awk -v a="$m" -v t="$threshold" 'BEGIN{exit !(a>=t)}'; then
                rec_vt=$vt
                break
            fi
        fi
    done

    REC_WORKERS=$rec_vt
    log "Phase 2 complete. Recommended workers: \033[1;36m$rec_vt\033[0m (Max median: $max_bw MiB/s)"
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