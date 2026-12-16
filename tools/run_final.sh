#!/usr/bin/env bash
# Final corpus driver (runbook 24.8). ONE headless session, all four platforms,
# one frozen box state, per-leg checkpointing. Replaces the remeasure_shares_
# protocol; does not modify run_tier1_conc.sh or the frozen remeasure tag.
#
# What is different from remeasure_shares_ (all deliberate, all in 24.8):
#   * dockerd json-file logs capped at max-size=64k / max-file=1 (24.8.1); the
#     cap applies to EVERY platform because k3s here runs `k3s server --docker`.
#   * headless: no graphical session, no interactive application, checked as a hard gate.
#   * idle_w recalibrated in THIS session state (5 stack states x 3 x 60 s),
#     never inherited.
#   * OpenWhisk legs: --repeat 6 --discard-warmup 1 (run_1 is a post-deploy
#     outlier: cp CPU-s 2.1-2.4x steady in every OW leg).
#   * psys recorded next to package RAPL; per-thread JVM CPU recorded on OW legs.
#   * each leg is its own run_lock_session invocation: a failed leg is retried
#     ONCE (stamp suffix _r2) and the session continues; every verdict is
#     appended to results/final_session/checkpoint.tsv as it happens.
#
# Run it (as root, from a system unit so it survives leaving the desktop):
#   sudo bash tools/run_final.sh --check      # pre-flight only, prints every problem
#   sudo bash tools/run_final.sh --dry-run    # pre-flight + the plan
#   see runbook 24.8.4 for the systemd-run launch command.
#
# --workload payload (runbook §28, W1): same session machinery, but the four handlers are
# swapped for the payload echo (workloads/payload/), every request is a text/plain POST of
# 1 KiB / 64 KiB / 512 KiB, concurrency is 1, 4, 8 on all platforms, and results go under
# the payload_ prefix. The handlers are restored when the session exits, however it exits.
#
# --workload memory (runbook §30, W2): every platform at c = 1/4/8 with two handler arms in the
# same session, mem_cache (256 KiB buffers, cache-resident) and mem_dram (64 MiB buffers, DRAM-
# bound), each a 5 ms copy loop. Both arms of a platform/c run back to back, order alternating.
# The handlers are swapped (and OF/Kn images rebuilt) before each leg whose arm differs from
# the last; OW runs with SAQEF_OW_LOGSTORE=driver (§29.3). Prefix mem_. Handlers restored on exit.
#
# --workload burst (runbook §31, W3): Part A's CPU-bound handler (no swap), each platform under
# three arrival patterns in the same session: steady (closed loop, c = 8, as Part A) and bursts
# of 100 or 500 simultaneous requests with 1 s idle after each (SAQEF_BURST). Failed requests are
# measured, not gated (only a run with no success is unusable). OW with the driver log store.
# Always with --hygiene (§30.11). Prefix burst_.
#
# --workload cold (runbook §32, W4): bursts of 100 into an EMPTY function pool (cold) against the
# same bursts into a grown pool (warm), per platform, Fn / Knative / OpenWhisk, plus one Fn steady
# leg (W3's B2/B4 for Fn within one session). Each platform's legs form a block; a session stopped
# by the power guard is continued with --part 2 (prefix cold_p2_), which runs only the blocks
# without a complete result in the earlier part(s). Prefix cold_. Always with --hygiene.
#
# --workload io (runbook §36, W5): every platform at c = 1/4/8 with four handler arms in the same
# session (workloads/io_<arm>): spin 5 ms, sleep 5 ms, disk (4 KiB pwrite + fsync) and mixed
# (2.5 ms spin + 2.5 ms sleep). For each platform/c the four arms run back to back, their order
# rotated with the platform and c. Fn runs the whole session with FN_DISABLE_READONLY_ROOTFS=1
# (§35.1), OW with SAQEF_OW_LOGSTORE=driver. Before any leg, the disk and mixed arms are probed
# on every platform; a platform whose disk write never reaches the disk (tmpfs, or a median wait
# under 50 us) is excluded from the disk arm (§36 rule 3). Last, the plain-Docker target
# (tools/plain_docker.py, spin and sleep at c = 1), skipped if the session is past PLAIN_DEADLINE_MIN.
# Prefix io_. Always with --hygiene. Handlers restored on exit.
# --block A|B (with --workload io, runbook §36.2 revision): the same design as two slots of ~3 h,
# A = OpenFaaS + Fn, B = Knative + OpenWhisk. Each slot calibrates only bare + its platforms
# (SAQEF_CALIB_STATES), probes and measures only its platforms, ends with its own plain-Docker
# target. Prefix io_a_ / io_b_. Every W5 prediction compares arms within one platform, so it
# stays within one session.
# --block B2 (runbook §36.8): slot B repeated whole after the io_b_ power cut, prefix io_b2_.
#
# --workload fail --block A|B (runbook §38, W6): failures, overload, half load and mixed traffic,
# one slot per launch (A = OpenFaaS + Fn, B = Knative + OpenWhisk). Per platform, with the
# workloads/w6_<arm> handlers: base (5 ms spin, c = 8), half (base handler at a fixed rate of half
# the base leg's throughput), over (base handler, c = 64), fail5 / fail20 (5 % / 20 % of calls
# answer HTTP 500 after their 5 ms) and alt (calls alternate spin / sleep). Slot B adds OpenWhisk
# with a 16-container pool (SAQEF_OW_POOL_MB=4608) at c = 4 and 8 and the 2-container pool at c = 4.
# Legs with designed or measured failures set their own success floor (SAQEF_MIN_SUCCESS_FRAC).
# Prefix w6_a_ / w6_b_. Always with --hygiene. Handlers restored on exit. The over legs send 3008
# requests (47 x 64): hey gives each of its c workers TOTAL / c requests and drops the remainder,
# so 3000 at c = 64 sent 2944 and failed the count gate (runbook §38.6, amendment §38.7).
# --block A2 (§38.7): slot A's base and over legs again (OpenFaaS + Fn), prefix w6_a2_.
#
# --workload efee (runbook §42, energy fee): the energy a platform adds per request. Every platform
# leg is bracketed by plain-Docker blocks (tools/plain_docker.py, the same function in one container,
# no platform): plain, OpenFaaS, plain, Fn, plain, Knative, plain, OpenWhisk standalone with its
# default log collector (cli), plain, OpenWhisk with the driver log store, plain, then the five
# platform legs again in reverse order, each followed by a plain block (10 platform legs, 11 plain
# blocks). One handler for all (workloads/io_sleep, a 5 ms wait; §42.9: io_noop), c = 1, and every measured run at
# the same fixed rate (EFEE_RATE requests/s: SAQEF_QPS for the platforms, --qps for plain). Fn with
# FN_DISABLE_READONLY_ROOTFS=1 as in W5. Prefix efee_. Always with --hygiene. Handlers restored on exit.
#
# --arm owlog29 (runbook §29): OpenWhisk only, CPU-bound handler, c = 1/4/8, each c measured
# twice in the same session: the standalone's default log collector (one `docker logs` per
# activation) and SAQEF_OW_LOGSTORE=driver (none). Order alternates per c. Prefix owlog29_.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Root's PATH, pinned. It resolves /usr/local/bin/hey -> /root/go/bin/hey, the build every
# earlier `sudo` leg used. ~/go/bin/hey is a DIFFERENT build and must not be picked up.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
HEY_SHA256="952be8d731a8fd264a75cd40c08fde38a0737c5be7a8e00a2b512b210484b3f3"   # /root/go/bin/hey
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

PFX="final_"
TOTAL=3000
LIGHT_REPEAT=5
OW_REPEAT=6
OW_DISCARD=1
LOG_MAX_SIZE="64k"
WAIT_HEADLESS_S=1200     # how long to wait for the desktop/interactive applications to go away
WAIT_KNATIVE_S=900       # how long to wait for knative-serving to be Ready after a docker restart
RESTORE_GUI=1
MIN_LOADED_MHZ=3200      # power gate (§31.14): capped = base clock, median 2440-2660 MHz; i5-1145G7 turbo 4400
POWER_PROBE_S="${SAQEF_POWER_PROBE_S:-3}"   # 0 skips the clock probe; allowed only with --check/--dry-run
PSU_DIR="${SAQEF_PSU_DIR:-/sys/class/power_supply}"   # tests point this at a fake tree; same restriction

CHECK_ONLY=0 DRY_RUN=0 WORKLOAD=cpu AMEND="" ARM="" RERUN="" HYGIENE=0 PART=1 BLOCK=""
while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK_ONLY=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --no-restore-gui) RESTORE_GUI=0 ;;
        --workload) WORKLOAD="${2:-}"; shift ;;
        --workload=*) WORKLOAD="${1#*=}" ;;
        --amend) AMEND="${2:-}"; shift ;;
        --arm) ARM="${2:-}"; shift ;;
        --rerun) RERUN="${2:-}"; shift ;;
        --hygiene) HYGIENE=1 ;;
        --part) PART="${2:-}"; shift ;;
        --block) BLOCK="${2:-}"; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
case "$WORKLOAD" in
    cpu) ;;
    payload) PFX="payload_" ;;
    memory) PFX="mem_" ;;
    burst) PFX="burst_"; HYGIENE=1 ;;   # §30.11: every session from W3 on prunes docker leftovers
    cold) PFX="cold_"; HYGIENE=1 ;;
    io) PFX="io_"; HYGIENE=1 ;;
    fail) PFX="w6_"; HYGIENE=1 ;;
    efee) PFX="efee_"; HYGIENE=1 ;;
    *) echo "unknown --workload '$WORKLOAD' (cpu|payload|memory|burst|cold|io|fail|efee)" >&2; exit 2 ;;
esac
# W4 legs (runbook §32), in run order: "block platform arm". A block is one platform's legs; the
# within-platform comparisons never cross a block. cold = pool emptied before every run
# (tools/pool.sh), no warm-up requests; warm = pool left as the previous run grew it, run_1
# (pool growth) discarded; b500 = W3's b500 into a grown pool (as §31.15) and steady = closed
# loop c = 8 (W3's steady arm): with them, W3's B2/B4 (defined on b500) can be judged for Fn
# within one session. cold / warm are b100.
COLD_LEGS=()
if [ "$WORKLOAD" = cold ]; then
    COLD_LEGS=("fn fn cold" "fn fn warm" "fn fn b500" "fn fn steady"
               "ow ow warm" "ow ow cold"
               "kn kn cold" "kn kn warm")
    [[ "$PART" =~ ^[1-9]$ ]] || { echo "--part takes 1-9" >&2; exit 2; }
    [ "$PART" = 1 ] || PFX="cold_p${PART}_"
elif [ "$PART" != 1 ]; then
    echo "--part needs --workload cold" >&2; exit 2
fi
# Blocks with a complete result in an earlier part: every leg passed, or failed twice (missing,
# rule 2). A block cut by the power guard is incomplete and runs again whole in the next part.
cold_done_blocks() {
    local k ck
    for k in $(seq 1 $((PART - 1))); do
        ck="$REPO/results/$( [ "$k" = 1 ] && echo cold_ || echo "cold_p${k}_")session/block_done.txt"
        [ -f "$ck" ] && cat "$ck"
    done | sort -u
}
# W3 legs (runbook §31.2), in run order: "platform arm". Arms: steady = closed loop c = 8;
# b100 / b500 = bursts of 100 / 500 simultaneous requests, BURST_GAP_S idle after each.
# Order alternates by platform so no arm is always first.
BURST_GAP_S=1
BURST_LEGS=()
if [ "$WORKLOAD" = burst ]; then
    BURST_LEGS=("of steady" "of b100" "of b500" "fn b500" "fn b100" "fn steady"
                "kn steady" "kn b100" "kn b500" "ow b500" "ow b100" "ow steady")
fi
burst_size() { case "$1" in b100) echo 100 ;; b500) echo 500 ;; *) echo "" ;; esac; }
# W2 legs (runbook §30.2), in run order: "c platform arm". For each c, each platform's two arms
# run back to back; which arm goes first alternates with the platform and with c, so neither
# arm is always first (a slow drift cannot line up with one arm).
MEM_LEGS=()
if [ "$WORKLOAD" = memory ]; then
    ci=0
    for c in 1 4 8; do
        pi=0
        for p in of fn kn ow; do
            if [ $(( (ci + pi) % 2 )) = 0 ]; then MEM_LEGS+=("$c $p cache" "$c $p dram")
            else MEM_LEGS+=("$c $p dram" "$c $p cache"); fi
            pi=$((pi + 1))
        done
        ci=$((ci + 1))
    done
fi
# Rerun of a whole W2 session under a new prefix (runbook §30.8): mem<N>_, never mem_, so the
# closed session can not be overwritten or pooled by a `--prefix mem_` glob. Implies --hygiene.
if [ -n "$RERUN" ]; then
    [ "$WORKLOAD" = memory ] || { echo "--rerun needs --workload memory" >&2; exit 2; }
    [[ "$RERUN" =~ ^[2-9]$ ]] || { echo "--rerun takes 2-9" >&2; exit 2; }
    PFX="mem${RERUN}_"; HYGIENE=1
fi
mem_kib() { case "$1" in cache) echo 256 ;; dram) echo 65536 ;; esac; }
# W5 legs (runbook §36.2), in run order: "c platform arm". For each c, each platform's four arms
# run back to back; the arm order is rotated with the platform and with c, so no arm is always
# first or last. Plain-Docker target last (PLAIN_LEGS), only if the session is on schedule.
IO_ARMS=(spin sleep disk mixed)
IO_LEGS=() PLAIN_LEGS=()
PLAIN_DEADLINE_MIN=420
IO_PLATS="of fn kn ow"
W6_PLATS=""
if [ -n "$BLOCK" ] && [ "$WORKLOAD" = fail ]; then
    case "$BLOCK" in
        A) W6_PLATS="of fn"; PFX="w6_a_"; export SAQEF_CALIB_STATES="openfaas,fn" ;;
        B) W6_PLATS="kn ow"; PFX="w6_b_"; export SAQEF_CALIB_STATES="knative,openwhisk" ;;
        A2) W6_PLATS="of fn"; PFX="w6_a2_"; export SAQEF_CALIB_STATES="openfaas,fn" ;;
        *) echo "--block with --workload fail takes A (OpenFaaS + Fn), B (Knative + OpenWhisk) or A2 (§38.7)" >&2; exit 2 ;;
    esac
elif [ "$WORKLOAD" = fail ]; then
    echo "--workload fail needs --block A or B (runbook §38)" >&2; exit 2
elif [ -n "$BLOCK" ]; then
    [ "$WORKLOAD" = io ] || { echo "--block needs --workload io or fail" >&2; exit 2; }
    case "$BLOCK" in
        A) IO_PLATS="of fn"; PFX="io_a_"; export SAQEF_CALIB_STATES="openfaas,fn" ;;
        B) IO_PLATS="kn ow"; PFX="io_b_"; export SAQEF_CALIB_STATES="knative,openwhisk" ;;
        B2) IO_PLATS="kn ow"; PFX="io_b2_"; export SAQEF_CALIB_STATES="knative,openwhisk" ;;
        *) echo "--block takes A (OpenFaaS + Fn), B (Knative + OpenWhisk) or B2 (B repeated, §36.8)" >&2; exit 2 ;;
    esac
    PLAIN_DEADLINE_MIN=210
fi
if [ "$WORKLOAD" = io ]; then
    ci=0
    for c in 1 4 8; do
        pi=0
        for p in of fn kn ow; do
            r=$(( (ci + pi) % 4 ))
            [[ " $IO_PLATS " == *" $p "* ]] && for k in 0 1 2 3; do IO_LEGS+=("$c $p ${IO_ARMS[$(( (r + k) % 4 ))]}"); done
            pi=$((pi + 1))
        done
        ci=$((ci + 1))
    done
    PLAIN_LEGS=("spin" "sleep")
fi
# W6 legs (runbook §38.2), in run order: "platform arm". Per platform, the legs that use the base
# handler first (base, then OpenWhisk's pool legs, half, over), then the three swapped arms in an
# order rotated with the platform, so no swapped arm is always first.
W6_LEGS=()
if [ "$WORKLOAD" = fail ]; then
    pi=0
    for p in of fn kn ow; do
        if [[ " $W6_PLATS " == *" $p "* ]] && [ "$BLOCK" = A2 ]; then
            W6_LEGS+=("$p base" "$p over")   # §38.7: only the legs O1-O4 need
        elif [[ " $W6_PLATS " == *" $p "* ]]; then
            W6_LEGS+=("$p base")
            [ "$p" = ow ] && W6_LEGS+=("$p pool16_c8" "$p pool16_c4" "$p pool2_c4")
            W6_LEGS+=("$p half" "$p over")
            sw=(fail5 fail20 alt)
            for k in 0 1 2; do W6_LEGS+=("$p ${sw[$(( (pi + k) % 3 ))]}"); done
        fi
        pi=$((pi + 1))
    done
fi
w6_handler() { case "$1" in fail5|fail20|alt) echo "$1" ;; *) echo base ;; esac; }
w6_conc() { case "$1" in over) echo 64 ;; pool16_c4|pool2_c4) echo 4 ;; *) echo 8 ;; esac; }
W6_OVER_TOTAL=3008   # a multiple of 64, so hey sends every request (§38.7)
w6_floor() { case "$1" in fail5) echo 0.94 ;; fail20) echo 0.79 ;; over) echo 0 ;; *) echo "" ;; esac; }
w6_leg_export() {   # platform arm [qps]: the leg's environment (w6_leg_unset clears it)
    local p="$1" arm="$2" f
    f=$(w6_floor "$arm"); [ -n "$f" ] && export SAQEF_MIN_SUCCESS_FRAC="$f"
    [ -n "${3:-}" ] && export SAQEF_QPS="$3"
    [ "$arm" = over ] && export SAQEF_SAMPLER_DEFER_NAMES=1
    [ "$p" = ow ] && export SAQEF_OW_LOGSTORE=driver
    case "$arm" in pool16_*) export SAQEF_OW_POOL_MB=4608 ;; esac
    export SAQEF_WORKLOAD_VARIANT="w6_$(w6_handler "$arm")" SAQEF_EXPECT_W6="$(w6_handler "$arm")"
    return 0
}
w6_leg_unset() {
    unset SAQEF_MIN_SUCCESS_FRAC SAQEF_QPS SAQEF_SAMPLER_DEFER_NAMES SAQEF_OW_LOGSTORE SAQEF_OW_POOL_MB SAQEF_WORKLOAD_VARIANT SAQEF_EXPECT_W6
}
w6_leg_args() {   # platform arm -> harness args (without the idle-w args)
    local p="$1" arm="$2"
    if [ "$p" = ow ] || [ "$arm" = over ]; then
        echo "--concurrency $(w6_conc "$arm") --repeat $OW_REPEAT --discard-warmup $OW_DISCARD$([ "$p" = ow ] && echo " --ow-duration 300")$([ "$arm" = over ] && echo " --total $W6_OVER_TOTAL")"
    else
        echo "--concurrency $(w6_conc "$arm") --repeat $LIGHT_REPEAT"
    fi
}
w6_leg_desc() {   # platform arm -> one plan line
    ( w6_leg_export "$1" "$2" "$([ "$2" = half ] && echo "HALF_OF_BASE")"
      env | grep -E '^SAQEF_(MIN_SUCCESS_FRAC|QPS|SAMPLER_DEFER_NAMES|OW_LOGSTORE|OW_POOL_MB|WORKLOAD_VARIANT)=' | sort | tr '\n' ' '
      w6_leg_args "$1" "$2" )
}
# Throughput of a passed leg (its median summary), for the half-load leg's rate.
leg_rps() {   # stamp platform(long)
    local st v
    for st in "$1" "$1_r2"; do
        v=$(leg_verdict "$st" "$2")
        [ "${v%% *}" = True ] && { echo "$v" | awk '{print $3}'; return 0; }
    done
    return 1
}
# Energy fee (runbook §42.2): "plain NN" or "plat P PASS", in run order. P: of fn kn owcli owdrv.
EFEE_RATE=60          # requests/s, every measured run (OpenWhisk's default log collector caps c = 1 near 100)
EFEE_PLAIN_REPEAT=3   # measured runs per plain block (+ its own 60 s idle probe)
EFEE_CONC=1           # hey workers, platform legs and plain blocks alike (§42.9: 4)
EFEE_IO=sleep         # handler arm, workloads/io_<arm> (§42.9: noop, a call that returns at once)
EFEE_STEPS=()
if [ "$WORKLOAD" = efee ]; then
    k=1
    passes=("1 of fn kn owcli owdrv" "2 owdrv owcli kn fn of")
    [ "$AMEND" = 42.9 ] && passes=("1 of fn kn" "2 kn fn of" "3 of fn kn")   # §42.9: light platforms, 3 passes
    for pa in "${passes[@]}"; do
        read -r pass plats <<< "$pa"
        [ "$pass" = 1 ] && { EFEE_STEPS+=("plain $(printf %02d $k)"); k=$((k + 1)); }
        for p in $plats; do
            EFEE_STEPS+=("plat $p $pass" "plain $(printf %02d $k)"); k=$((k + 1))
        done
    done
fi
efee_short() { case "$1" in owcli|owdrv) echo ow ;; *) echo "$1" ;; esac; }
efee_logstore() { case "$1" in owcli) echo cli ;; owdrv) echo driver ;; esac; }
PAYLOAD_SIZES=(1k 64k 512k)
# Amendments: a fixed, named set of legs, run under their own prefix so they can never be
# mistaken for the main session. Each must be pre-registered in the COMMITTED runbook
# (pre-flight check 7). Not a generic leg picker: §28.4 rule 2 forbids ad hoc re-runs.
AMEND_LEGS=() EFEE_AMEND_PLATS=""
BURST_REPEAT=$LIGHT_REPEAT BURST_DISCARD=0 BURST_DEFER=0   # light-platform burst legs; §31.13 overrides for Fn
if [ -n "$AMEND" ]; then
    case "$WORKLOAD:$AMEND" in
        # Kn c=8 at 1k/64k (no citable leg on 2026-10-03) + Kn 512k c=8 as the bridge cell
        payload:28.8) AMEND_LEGS=("1k 8 kn" "64k 8 kn" "512k 8 kn"); PFX="payload_amend${AMEND/./_}_" ;;
        # §33.1: W1's last missing Knative cell (64k c=8, quiet gate 4x) + 28.8's 512k bridge
        payload:33.1) AMEND_LEGS=("64k 8 kn" "512k 8 kn"); PFX="payload_amend${AMEND/./_}_"; HYGIENE=1 ;;
        # §33.2: OpenWhisk log-store arm at c=8, both stores in one session (handled with --arm)
        cpu:33.2) [ "$ARM" = owlog29 ] || { echo "amendment 33.2 needs --arm owlog29" >&2; exit 2; } ;;
        # §31.13: only Fn's two missing W3 legs (31.10 was withdrawn before data), run_1 (pool
        # growth) discarded, container names resolved off the sampling thread (§31.12)
        # §31.15: the same two legs and design again, power gate passing (31.13 ran capped,
        # §31.14 C). 31.13 is closed and refused so its directories cannot be overwritten.
        burst:31.15) BURST_LEGS=("fn b500" "fn b100"); BURST_REPEAT=$OW_REPEAT
                     BURST_DISCARD=$OW_DISCARD BURST_DEFER=1; PFX="burst_amend${AMEND/./_}_" ;;
        burst:31.13) echo "amendment 31.13 is closed (outcome §31.14); its re-run is --amend 31.15" >&2; exit 2 ;;
        # §42.9: the three light platforms again at 300 requests/s, c = 4, 15000 requests per run
        # (efee_ fees not resolved at 60/s; efee_of_2 overlapped an upgrade). §42.8 withdrawn before data.
        efee:42.9) PFX="efee_amend${AMEND/./_}_"; EFEE_AMEND_PLATS="of fn kn"; export SAQEF_CALIB_STATES="openfaas,fn,knative"
                   EFEE_RATE=300; EFEE_CONC=4; EFEE_PLAIN_REPEAT=5; TOTAL=15000; EFEE_IO=noop ;;
        efee:42.8) echo "amendment 42.8 was withdrawn before any data; the redo is --amend 42.9 (runbook §42.9)" >&2; exit 2 ;;
        payload:*|burst:*|efee:*) echo "unknown amendment '$AMEND' for --workload $WORKLOAD (known: payload 28.8 33.1, burst 31.15, efee 42.9)" >&2; exit 2 ;;
        *) echo "--amend needs --workload payload, burst or efee" >&2; exit 2 ;;
    esac
fi
# Arms: a fixed, named comparison under its own prefix, pre-registered in the committed
# runbook (pre-flight check 7). ARM_LEGS entries: "c logstore".
ARM_LEGS=()
if [ -n "$ARM" ]; then
    [ "$WORKLOAD" = cpu ] && { [ -z "$AMEND" ] || [ "$AMEND" = 33.2 ]; } || { echo "--arm needs --workload cpu and no --amend (except 33.2)" >&2; exit 2; }
    case "$ARM" in
        # §29: alternating order per c, so a slow drift cannot line up with one log store
        owlog29) ARM_LEGS=("1 cli" "1 driver" "4 driver" "4 cli" "8 cli" "8 driver") ;;
        *) echo "unknown arm '$ARM' (known: owlog29)" >&2; exit 2 ;;
    esac
    PFX="${ARM}_"
    # §33.2: only c=8, both stores (the cli leg failed the quiet gate twice in owlog29_)
    if [ "$AMEND" = 33.2 ]; then ARM_LEGS=("8 cli" "8 driver"); PFX="${ARM}_amend33_2_"; HYGIENE=1; fi
fi

declare -A LONG=([of]=openfaas [fn]=fn [kn]=knative [ow]=openwhisk)
SESS="$REPO/results/${PFX}session"
BOX="$REPO/results/${PFX}box_state"
CKPT="$SESS/checkpoint.tsv"
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
say() { echo "[$(ts)] $*"; }
problems=()
bad() { problems+=("$1"); echo "  PROBLEM: $1"; }

# ----------------------------------------------------------------- pre-flight
graphical_sessions() {
    local s t out=""
    for s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
        t=$(loginctl show-session "$s" -p Type --value 2>/dev/null)
        case "$t" in x11|wayland|mir) out="$out $s($t)" ;; esac
    done
    systemctl is-active --quiet display-manager 2>/dev/null && out="$out display-manager"
    echo "$out"
}
interactive_apps_running() {
    # Heavy interactive applications that must be closed before a night. Process-name pattern
    # (an extended-regex alternation) from tools/busy_procs.local if present (machine-specific,
    # not committed), else a generic default.
    local pat
    pat=$(head -1 "$(dirname "$0")/busy_procs.local" 2>/dev/null)
    [ -n "$pat" ] || pat='code|firefox|chrome'
    pgrep -a -f "(^|/)(${pat})( |\$)" 2>/dev/null | grep -v -e pgrep -e run_final || true
}
knative_ready() {
    local notready
    notready=$(kubectl get pods -n knative-serving --no-headers 2>/dev/null \
        | awk '{split($2,a,"/"); if (a[1]!=a[2] || $3!="Running") print $1}')
    [ -n "$(kubectl get pods -n knative-serving --no-headers 2>/dev/null)" ] && [ -z "$notready" ]
}
epp_values() {
    cat /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference 2>/dev/null | sort | uniq -c | tr '\n' ' '
}
# Power supply (runbook §31.14): on battery, or on a charger that does not charge a low battery,
# the laptop's firmware holds every core near 2.5 GHz (turbo 4.4). The OS settings above stay
# "performance", so only the clock under load shows it. Control-plane CPU per invocation then
# rises 20-32 % while the wall-time-spin handler's does not (31.13, and mem_ at 32-35 % battery).
ac_online() {   # 1 if any Mains supply is online
    local p
    for p in "$PSU_DIR"/*; do
        [ "$(cat "$p/type" 2>/dev/null)" = Mains ] && [ "$(cat "$p/online" 2>/dev/null)" = 1 ] && { echo 1; return; }
    done
    echo 0
}
battery_status() {   # "<status> <capacity>%" of the first battery, or "none"
    local p
    for p in "$PSU_DIR"/*; do
        [ "$(cat "$p/type" 2>/dev/null)" = Battery ] && { echo "$(cat "$p/status" 2>/dev/null) $(cat "$p/capacity" 2>/dev/null)%"; return; }
    done
    echo none
}
power_state() {
    echo "ac_online=$(ac_online) battery=$(battery_status | tr ' ' '/')"
}
loaded_clock_mhz() {   # median core clock while 4 cores spin for POWER_PROBE_S seconds
    python3 - "$POWER_PROBE_S" <<'PY'
import glob, multiprocessing as mp, sys, time
dur = float(sys.argv[1])
def spin(t):
    end = time.time() + t
    while time.time() < end:
        pass
ctx = mp.get_context("fork")   # the script comes from stdin, so spawn/forkserver cannot import it
ps = [ctx.Process(target=spin, args=(dur,)) for _ in range(4)]
for p in ps:
    p.start()
time.sleep(dur * 2 / 3)
f = [int(open(x).read()) // 1000 for x in glob.glob("/sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq")]
for p in ps:
    p.join()
f.sort()
print(f[len(f) // 2] if f else 0)
PY
}

# §33 amendments only: a session directory without DONE = stopped (power guard, abort, crash).
stopped_amendment() {
    case "$AMEND" in 33.*) ;; *) return 1 ;; esac
    [ -d "$SESS" ] && [ ! -f "$SESS/DONE" ]
}
archive_stopped() {
    local dest="$REPO/results/aborted_$(date -u +%Y%m%dT%H%MZ)" p
    mkdir -p "$dest/idle_w_calibration"
    for p in "$REPO"/results/*_cpubound_lock_${PFX}* "$REPO"/results/lock_session_${PFX}* \
             "$REPO"/results/idle_probe_${PFX}* "$REPO"/results/${PFX}box_state "$SESS"; do
        [ -e "$p" ] && mv "$p" "$dest/"
    done
    [ -e "$REPO/results/idle_w_calibration/lock_${PFX}calib" ] && mv "$REPO/results/idle_w_calibration/lock_${PFX}calib" "$dest/idle_w_calibration/"
    echo "$dest"
}

# Ubuntu's daily package timers (§42.7). go.sh stops them for a session; the exit trap starts
# them again (only those enabled; a stop does not survive a reboot anyway).
APT_TIMERS="apt-daily.timer apt-daily-upgrade.timer"
apt_jobs_active() {
    local u
    for u in apt-daily.service apt-daily-upgrade.service; do
        systemctl is-active --quiet "$u" 2>/dev/null && printf ' %s' "$u"
    done
    return 0
}
apt_timers_state() {
    local t
    for t in $APT_TIMERS; do printf '%s=%s ' "$t" "$(systemctl is-active "$t" 2>/dev/null)"; done
}
restore_apt_timers() {
    local t
    for t in $APT_TIMERS; do
        systemctl is-enabled --quiet "$t" 2>/dev/null && systemctl start --no-block "$t" 2>/dev/null
    done
    return 0
}

preflight() {
    problems=()
    echo "== pre-flight ($(ts))"
    [ "$(id -u)" -eq 0 ] || bad "must run as root (sudo / systemd-run)"
    local heyp heys
    heyp=$(readlink -f "$(command -v hey 2>/dev/null)" 2>/dev/null)
    if [ -z "$heyp" ]; then bad "hey not on PATH ($PATH)"
    else
        heys=$(sha256sum "$heyp" | cut -d' ' -f1)
        [ "$heys" = "$HEY_SHA256" ] || bad "hey resolves to $heyp sha256 $heys, not the corpus build $HEY_SHA256"
        echo "  hey: $heyp (corpus build)"
    fi

    # 1. log cap: configured, loaded, and present on running containers
    if ! python3 - "$LOG_MAX_SIZE" <<'PY'
import json, sys
want = sys.argv[1]
try:
    c = json.load(open("/etc/docker/daemon.json"))
except Exception as e:
    sys.exit("daemon.json unreadable: %s" % e)
o = c.get("log-opts", {})
ok = c.get("log-driver", "json-file") == "json-file" and o.get("max-size") == want and str(o.get("max-file")) == "1"
sys.exit(0 if ok else "daemon.json log-opts %r, want max-size=%s max-file=1" % (o, want))
PY
    then bad "/etc/docker/daemon.json does not set json-file max-size=$LOG_MAX_SIZE max-file=1"
    else
        local dj_m dk_m
        dj_m=$(stat -c %Y /etc/docker/daemon.json)
        dk_m=$(systemctl show docker --timestamp=unix -p ActiveEnterTimestamp --value | tr -d @)
        [ "$dk_m" -gt "$dj_m" ] || bad "dockerd started before daemon.json was written -- restart docker"
        local cid ms
        cid=$(docker ps -q --filter name=k8s_ | head -1)
        if [ -z "$cid" ]; then bad "no running k8s_* container to verify the log cap on"
        else
            ms=$(docker inspect -f '{{index .HostConfig.LogConfig.Config "max-size"}}' "$cid" 2>/dev/null)
            [ "$ms" = "$LOG_MAX_SIZE" ] || bad "running k8s_* container has max-size='$ms' (want $LOG_MAX_SIZE) -- pods predate the restart"
        fi
        echo "  log cap: daemon.json + docker restart + live containers checked"
    fi

    # 2. Knative substrate Ready (it is recreated by the docker restart)
    if knative_ready; then echo "  knative-serving: all pods Ready"
    else bad "knative-serving pods not all Ready"; fi

    # 3. frequency policy: recorded, and uniform
    if command -v powerprofilesctl >/dev/null; then
        [ "$(powerprofilesctl get 2>/dev/null)" = performance ] || powerprofilesctl set performance 2>/dev/null || true
        [ "$(powerprofilesctl get 2>/dev/null)" = performance ] || bad "power profile is '$(powerprofilesctl get 2>/dev/null)', not performance"
    fi
    local epp; epp=$(epp_values)
    case "$epp" in
        *performance*) [ "$(echo "$epp" | wc -w)" -eq 2 ] || bad "EPP not uniform across CPUs: $epp" ;;
        *) bad "EPP is not performance: $epp" ;;
    esac
    echo "  EPP: $epp governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor) no_turbo: $(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null)"

    # 4. no previous final_ results (run_lock_session refuses to clobber anyway). Exception (§33):
    # a §33 amendment session that stopped before finishing is archived whole at launch and the
    # amendment starts again; nothing from the stopped attempt is used.
    local collide
    collide=$(ls -d "$REPO"/results/*_cpubound_lock_${PFX}* "$REPO"/results/lock_session_${PFX}* 2>/dev/null || true)
    if [ -n "$collide" ] && stopped_amendment; then
        echo "  earlier attempt of $PFX stopped before finishing: it will be archived as results/aborted_<UTC>/ and not used (§33)"
    else
        [ -z "$collide" ] || bad "results for prefix $PFX already exist: $(echo $collide | tr ' ' ',')"
    fi

    # 5. measurement-path code committed (the run must correspond to a commit)
    local dirty
    # The handlers are part of the measured path too: a payload session swaps them in the
    # working tree, so they must start clean (go.sh restores a leftover swap itself).
    dirty=$(git -c safe.directory="$REPO" -C "$REPO" status --porcelain -- saqef saqef_harness.py platforms tools/run_lock_session.sh tools/run_final.sh tools/jvm_thread_sampler.py tools/workload.sh tools/pool.sh workloads tools/plain_docker.py run_saqef.sh hello OF_FUNCTION KNATIVE_FUNCTION OW_FUNCTION 2>&1) || bad "git status failed: $dirty"
    [ -z "$dirty" ] || bad "uncommitted measurement-path changes: $(echo "$dirty" | tr '\n' ';')"

    # 7. an amendment runs only if its pre-registration is committed. Read the committed
    # runbook once: piping `git show` into `grep -q` under pipefail races (grep exits on the
    # match, git gets SIGPIPE, the pipeline returns 141 and a registered line reads as missing).
    local prereg
    prereg=$(git -c safe.directory="$REPO" -C "$REPO" show HEAD:TROUBLESHOOTING_RUNBOOK.md 2>/dev/null) \
        || bad "cannot read the committed runbook (git show HEAD:TROUBLESHOOTING_RUNBOOK.md)"
    if [ -n "$AMEND" ] && ! grep -qF "Amendment $AMEND: pre-registered" <<<"$prereg"; then
        bad "amendment $AMEND is not pre-registered in the committed runbook (need the line 'Amendment $AMEND: pre-registered')"
    fi
    if [ "$WORKLOAD" = memory ] && ! grep -qF "Workload memory: pre-registered" <<<"$prereg"; then
        bad "W2 is not pre-registered in the committed runbook (need the line 'Workload memory: pre-registered')"
    fi
    if [ -n "$RERUN" ] && ! grep -qF "Workload memory rerun $RERUN: pre-registered" <<<"$prereg"; then
        bad "W2 rerun $RERUN is not pre-registered in the committed runbook (need the line 'Workload memory rerun $RERUN: pre-registered')"
    fi
    if [ "$WORKLOAD" = burst ] && ! grep -qF "Workload burst: pre-registered" <<<"$prereg"; then
        bad "W3 is not pre-registered in the committed runbook (need the line 'Workload burst: pre-registered')"
    fi
    if [ "$WORKLOAD" = fail ] && ! grep -qF "Workload fail: pre-registered" <<<"$prereg"; then
        bad "W6 is not pre-registered in the committed runbook (need the line 'Workload fail: pre-registered')"
    fi
    if [ "$WORKLOAD" = io ] && ! grep -qF "Workload io: pre-registered" <<<"$prereg"; then
        bad "W5 is not pre-registered in the committed runbook (need the line 'Workload io: pre-registered')"
    fi
    if [ "$WORKLOAD" = fail ] && [ "$BLOCK" = A2 ] && ! grep -qF "Amendment w6_a2: pre-registered" <<<"$prereg"; then
        bad "the W6 slot A over repeat is not pre-registered in the committed runbook (need the line 'Amendment w6_a2: pre-registered')"
    fi
    if [ "$BLOCK" = B2 ] && ! grep -qF "Amendment io_b2: pre-registered" <<<"$prereg"; then
        bad "the slot B repeat is not pre-registered in the committed runbook (need the line 'Amendment io_b2: pre-registered')"
    fi
    if [ "$WORKLOAD" = cold ] && ! grep -qF "Workload cold: pre-registered" <<<"$prereg"; then
        bad "W4 is not pre-registered in the committed runbook (need the line 'Workload cold: pre-registered')"
    fi
    if [ "$WORKLOAD" = cold ] && [ "$PART" != 1 ] && [ -z "$(cold_done_blocks; ls -d "$REPO"/results/cold_session 2>/dev/null)" ]; then
        bad "--part $PART: no earlier W4 part on disk (results/cold_session) to continue"
    fi
    if [ "$WORKLOAD" = efee ] && ! grep -qF "Workload efee: pre-registered" <<<"$prereg"; then
        bad "the energy fee session is not pre-registered in the committed runbook (need the line 'Workload efee: pre-registered')"
    fi
    if [ -n "$ARM" ] && ! grep -qF "Arm $ARM: pre-registered" <<<"$prereg"; then
        bad "arm $ARM is not pre-registered in the committed runbook (need the line 'Arm $ARM: pre-registered')"
    fi

    # 8. power: on mains, battery not draining, and the cores reach full clock under load (§31.14)
    [ "$(ac_online)" = 1 ] || bad "not on mains power ($(power_state)) -- plug in the charger"
    case "$(battery_status)" in
        Discharging*) bad "battery is discharging ($(power_state)) -- the charger is not powering the box" ;;
    esac
    if [ -n "${SAQEF_PSU_DIR:-}" ] && [ "$CHECK_ONLY" != 1 ] && [ "$DRY_RUN" != 1 ]; then
        bad "SAQEF_PSU_DIR (fake power-supply tree) is only allowed with --check/--dry-run"
    fi
    if [ "$POWER_PROBE_S" = 0 ]; then
        [ "$CHECK_ONLY" = 1 ] || [ "$DRY_RUN" = 1 ] || bad "SAQEF_POWER_PROBE_S=0 (clock probe off) is only allowed with --check/--dry-run"
        echo "  power: $(power_state), clock probe skipped (SAQEF_POWER_PROBE_S=0)"
    else
        local mhz; mhz=$(loaded_clock_mhz 2>/dev/null); [[ "$mhz" =~ ^[0-9]+$ ]] || mhz=0   # probe failure fails the gate
        echo "  power: $(power_state), clock under 4-core load ${mhz} MHz (need >= $MIN_LOADED_MHZ)"
        [ "$mhz" -ge "$MIN_LOADED_MHZ" ] || bad "CPU held at ${mhz} MHz under load (need >= $MIN_LOADED_MHZ): firmware power cap -- use the full-power charger, let the battery charge (§31.14)"
    fi

    # 9. no system package job running (§42.7: an unattended upgrade ran inside efee_of_2; go.sh
    # stops the apt timers for the session and waits out a running job before launching)
    local aj; aj=$(apt_jobs_active)
    [ -z "$aj" ] || bad "system package job running:$aj -- wait for it to finish"
    echo "  apt timers: $(apt_timers_state)"

    # 6. headless + no interactive applications
    local g ag
    g=$(graphical_sessions); ag=$(interactive_apps_running)
    [ -z "$g" ] || bad "graphical session(s) still up:$g"
    [ -z "$ag" ] || bad "interactive application(s) running: $(echo "$ag" | head -3 | tr '\n' ';')"
}

# Wait (bounded) for the conditions the operator creates AFTER launching:
# leaving the desktop, quitting interactive applications, Knative coming back after the restart.
wait_for_box() {
    local waited=0
    while [ "$waited" -lt "$WAIT_HEADLESS_S" ]; do
        if [ -z "$(graphical_sessions)" ] && [ -z "$(interactive_apps_running)" ] && knative_ready; then
            say "box headless, no interactive applications, knative Ready (after ${waited}s); settling 60 s"
            sleep 60
            return 0
        fi
        sleep 10; waited=$((waited + 10))
    done
    return 1
}

snapshot_box() {   # pre|post -- two files, so the post snapshot cannot overwrite the pre one
    mkdir -p "$BOX"
    {
        echo "ts_utc: $(ts)"
        echo "git: $(git -c safe.directory="$REPO" -C "$REPO" describe --always --dirty --tags 2>/dev/null) $(git -c safe.directory="$REPO" -C "$REPO" rev-parse HEAD)"
        echo "workload: $WORKLOAD${BLOCK:+ block $BLOCK}"
        echo "fn_disable_readonly_rootfs: ${FN_DISABLE_READONLY_ROOTFS:-unset}"
        echo "handlers: $(cd "$REPO" && sha256sum hello/func.py OF_FUNCTION/handler.py OF_FUNCTION/index.py KNATIVE_FUNCTION/app.py OW_FUNCTION/hello.py | awk '{printf "%s=%s ", $2, substr($1,1,12)}')"
        echo "uname: $(uname -a)"
        echo "apt: $(apt_timers_state)jobs:$(apt_jobs_active)"
        echo "hey: $(readlink -f "$(command -v hey)") $(sha256sum "$(readlink -f "$(command -v hey)")" | cut -d' ' -f1)"
        echo "power_profile: $(powerprofilesctl get 2>/dev/null)"
        echo "epp: $(epp_values)"
        echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
        echo "no_turbo: $(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null)"
        echo "power: $(power_state) charge_types: $(cat /sys/class/power_supply/BAT*/charge_types 2>/dev/null | head -1)"
        echo "default_target: $(systemctl get-default) active_graphical: $(systemctl is-active graphical.target)"
        echo "daemon.json: $(tr -d '\n' < /etc/docker/daemon.json)"
        echo "docker_started: $(systemctl show docker -p ActiveEnterTimestamp --value)"
        echo "k3s_exec: $(systemctl show k3s -p ExecStart --value | tr -s ' ' | head -c 300)"
        echo "docker_objects: images=$(docker images -aq | wc -l) dangling=$(docker images -qf dangling=true | wc -l) volumes=$(docker volume ls -q | wc -l) containers=$(docker ps -aq | wc -l)"
        echo "sessions:"; loginctl list-sessions --no-legend
        echo "temps:"; for z in /sys/class/thermal/thermal_zone*; do echo "  $(cat $z/type) $(cat $z/temp)"; done
    } > "$BOX/box_state_$1.txt" 2>&1
    cp /etc/docker/daemon.json "$BOX/daemon.json" 2>/dev/null || true
}

# Docker leftovers raise the daemons' idle CPU: every fnserver and OpenFaaS deploy leaves an
# anonymous volume, every handler rebuild a dangling image. 172 volumes + 153 dangling images
# put containerd + dockerd at ~1.3 cores idle and failed 16 W2 legs on the quiet gate; pruning
# them took it to ~0.2 core (runbook §30.7 B). Both prunes skip anything a container uses.
# Runs only with --hygiene (default off; closed sessions unchanged), before each leg attempt,
# so the leg's own settle + quiet gate see its aftermath.
box_hygiene() {   # label
    [ "$HYGIENE" = 1 ] || return 0
    local v i
    v=$(docker volume prune -f 2>&1 | grep -c '^[0-9a-f]\{64\}$')
    i=$(docker image prune -f 2>&1 | grep -ci '^deleted: ')
    say "    hygiene ($1): removed $v unused anonymous volume(s), $i dangling image layer(s); now $(docker volume ls -q | wc -l) volume(s), $(docker images -aq | wc -l) image(s)"
}

pkg_temp() {
    local z
    for z in /sys/class/thermal/thermal_zone*; do
        [ "$(cat $z/type)" = x86_pkg_temp ] && { echo $(( $(cat $z/temp) / 1000 )); return; }
    done
    echo NA
}

# ----------------------------------------------------------------- legs
SAQEF="python3 $REPO/saqef"
cleanup_platform() {
    $SAQEF teardown --platform "$1" >/dev/null 2>&1 || true
    if [ "$1" = knative ]; then
        local w=0
        while [ $w -lt 360 ] && docker ps --format '{{.Names}}' | grep -qE 'user-container|queue-proxy|hello-0000'; do
            sleep 5; w=$((w + 5))
        done
    fi
    sleep 5
}

leg_verdict() {   # stamp platform -> "gates_ok share rps"
    python3 - "$REPO" "$1" "$2" <<'PY'
import json, os, sys
repo, stamp, plat = sys.argv[1:]
try:
    d = json.load(open(os.path.join(repo, "results", "lock_session_%s" % stamp, "lock_summary.json")))
    p = d["platforms"][plat]
    s = json.load(open(os.path.join(repo, p["outdir"], "summary.json")))
    print(p.get("gates_ok"), p.get("cp_dynamic_share_pct"), s.get("throughput_rps"))
except Exception as e:
    print("False NA NA")
PY
}

# Poll /proc/stat every 5 s until the box is <= 10 % busy (margin under the harness's
# 15 % quiet gate), at most 180 s. On timeout carry on: the quiet gate still decides.
wait_quiet() {
    local w=0 b
    while [ $w -lt 180 ]; do
        b=$(python3 - <<'PY'
import time
def busy():
    v = list(map(int, open("/proc/stat").readline().split()[1:]))
    return sum(v) - v[3] - v[4], sum(v)
b0, t0 = busy(); time.sleep(5); b1, t1 = busy()
print(round(100.0 * (b1 - b0) / max(1, t1 - t0), 1))
PY
)
        w=$((w + 5))
        if python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) <= 10.0 else 1)" "$b"; then
            say "    box quiet before retry: ${b}% busy after ${w}s"; return 0
        fi
    done
    say "    box still ${b}% busy after 180s; retrying anyway (the quiet gate decides)"
}

# Expected OW activation-store growth: ~2 bytes retained per payload byte (JVM UTF-16
# strings), measured 2026-10-03; at 512 KiB the ~8.5 GB heap runs out near 8,000 activations.
ow_heap_note() {   # body_file repeat total
    local b
    b=$(stat -c %s "$1" 2>/dev/null) || return 0
    say "    OW expected retained: $(( 2 * b * $2 * $3 / 1024 / 1024 )) MB over $2 x $3 activations (heap dies near 8500 MB)"
}

# run_one STAMP PLATFORM(short) PLATFORM(long) ARGS...
run_one() {
    local stamp="$1" short="$2" long="$3"; shift 3
    local attempt rc v t0 t1 st sampler
    for attempt in 1 2; do
        st="$stamp"; [ "$attempt" = 2 ] && st="${stamp}_r2"
        t0=$(pkg_temp)
        box_hygiene "$st"
        say ">>> leg $st ($long) attempt $attempt"
        # Power can change mid-session (burst_: unplugged at 12:59 UTC, two OW legs on battery).
        # Off mains or draining: stop before measuring anything more (§31.14).
        say "    power: $(power_state)"
        if [ "$(ac_online)" != 1 ] || [ "$(battery_status | cut -d' ' -f1)" = Discharging ]; then
            say "ABORT: power lost before leg $st ($(power_state)); legs so far are kept, nothing more measured"
            exit 8
        fi
        # ... and during it: a background poll every 5 s. An outage mid-leg would otherwise go
        # unnoticed until the next leg (the check above runs only before an attempt).
        ( while :; do echo "$(date -u +%H:%M:%S) $(power_state)"; sleep 5; done ) > "$SESS/power_${st}.log" 2>&1 &
        local ppoll=$!
        sampler=""
        if [ "$short" = ow ]; then
            python3 "$REPO/tools/jvm_thread_sampler.py" --out "$SESS/jvm_threads_${st}.csv" &
            sampler=$!
        fi
        bash "$REPO/tools/run_lock_session.sh" --stamp "$st" --platforms "$short" \
            --total "$TOTAL" --cpu-probe 60 --rapl-fit-warn "$@" \
            >> "$SESS/leg_${st}.log" 2>&1
        rc=$?
        [ -n "$sampler" ] && { kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null; }
        kill "$ppoll" 2>/dev/null; wait "$ppoll" 2>/dev/null
        if grep -qE 'ac_online=0|battery=Discharging' "$SESS/power_${st}.log"; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(ts)" "$st" "$long" "$attempt" "power" "False" "NA" "NA" "$t0" "$(pkg_temp)" >> "$CKPT"
            say "ABORT: power lost DURING leg $st ($(grep -m1 -E 'ac_online=0|battery=Discharging' "$SESS/power_${st}.log")); this leg does not count, nothing more measured"
            exit 8
        fi
        t1=$(pkg_temp)
        v=$(leg_verdict "$st" "$long")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(ts)" "$st" "$long" "$attempt" "$rc" "$v" "$t0" "$t1" \
            | tr ' ' '\t' >> "$CKPT"
        say "    rc=$rc verdict(gates_ok share rps)=$v pkg_temp ${t0}->${t1}C"
        if [ "$rc" = 0 ] && [ "${v%% *}" = True ]; then return 0; fi
        cleanup_platform "$long"
        # Settle before the retry: right after a 16-pod Knative teardown containerd is still
        # busy and the _r2 leg fails the quiet gate (2026-10-03: 1kc8_kn_r2, 64kc8_kn_r2).
        [ "$attempt" = 1 ] && wait_quiet
    done
    say "    leg $stamp FAILED twice -- recorded, not retried again (24.8.3 stop rule)"
    return 1
}

# W4 (runbook §32): repeat / discard / warm-up and the environment of one leg.
cold_leg_args() {   # platform arm -> harness args (without the idle-w args)
    local p="$1" arm="$2"
    case "$arm" in
        cold) if [ "$p" = ow ]; then echo "--concurrency 100 --repeat $OW_REPEAT --discard-warmup $OW_DISCARD --warmup 0 --ow-duration 300"
              else echo "--concurrency 100 --repeat $LIGHT_REPEAT --warmup 0"; fi ;;
        b500) echo "--concurrency 500 --repeat $OW_REPEAT --discard-warmup $OW_DISCARD" ;;
        warm) echo "--concurrency 100 --repeat $OW_REPEAT --discard-warmup $OW_DISCARD$([ "$p" = ow ] && echo " --ow-duration 300")" ;;
        steady) echo "--concurrency 8 --repeat $LIGHT_REPEAT" ;;
    esac
}
cold_leg_export() { # platform arm: export the leg's environment (cold_leg_unset clears it)
    local p="$1" arm="$2"
    export SAQEF_SAMPLER_DEFER_NAMES=1 SAQEF_POOL_CMD="bash $REPO/tools/pool.sh ${LONG[$p]}"
    case "$arm" in cold|warm) export SAQEF_BURST="100:${BURST_GAP_S}" ;; b500) export SAQEF_BURST="500:${BURST_GAP_S}" ;; esac
    [ "$arm" = cold ] && export SAQEF_POOL_RESET=1
    [ "$p" = kn ] && export SAQEF_KN_SCALE_FROM_ZERO=1
    [ "$p" = ow ] && export SAQEF_OW_LOGSTORE=driver
    return 0
}
cold_leg_unset() {
    unset SAQEF_SAMPLER_DEFER_NAMES SAQEF_POOL_CMD SAQEF_BURST SAQEF_POOL_RESET SAQEF_KN_SCALE_FROM_ZERO SAQEF_OW_LOGSTORE
}
cold_leg_desc() {   # platform arm -> one plan line (environment + harness args)
    ( cold_leg_export "$1" "$2"
      env | grep -E '^SAQEF_(SAMPLER_DEFER_NAMES|POOL_CMD|BURST|POOL_RESET|KN_SCALE_FROM_ZERO|OW_LOGSTORE)=' | sort | tr '\n' ' '
      cold_leg_args "$1" "$2" )
}

read_calib() {   # calib_dir state -> median
    python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["median_w"])' "$1/idle_w_$2.txt"
}

# ----------------------------------------------------------------- main
if [ "$CHECK_ONLY" = 1 ] || [ "$DRY_RUN" = 1 ]; then
    preflight
    if [ "$DRY_RUN" = 1 ]; then
        echo; echo "== plan (workload: $WORKLOAD)"
        if [ "$WORKLOAD" = payload ]; then
            echo "  swap handlers -> workloads/payload, rebuild OF/Kn images, write bodies, probe all 4 platforms"
        elif [ "$WORKLOAD" = memory ]; then
            echo "  probe both arms on all 4 platforms (swap, rebuild OF/Kn, deploy, GET, reply names the arm's kib)"
        elif [ "$WORKLOAD" = fail ]; then
            echo "  probe the w6_fail20 and w6_alt arms on: $W6_PLATS (swap, rebuild OF/Kn, deploy, 200 GETs (Knative 2000, §38.9) at c = 1 and as many at c = 8; 2xx replies name the arm, non-2xx share as designed)"
        elif [ "$WORKLOAD" = io ]; then
            echo "  FN_DISABLE_READONLY_ROOTFS=1 for the whole session (Fn, §35.1)"
            echo "  probe the disk and mixed arms on: $IO_PLATS (swap, rebuild OF/Kn, deploy, GET at c = 1 and 8, reply names io=ARM); disk: tmpfs or median wait < 50 us excludes that platform from the disk arm"
        elif [ "$WORKLOAD" = efee ]; then
            echo "  FN_DISABLE_READONLY_ROOTFS=1 for the whole session (Fn, as W5)"
            echo "  swap handlers -> workloads/io_${EFEE_IO} ($([ "$EFEE_IO" = noop ] && echo "returns at once" || echo "5 ms wait")), rebuild OF/Kn images"
        else
            echo "  rebuild OF/Kn images from the working-tree handlers"
        fi
        [ "$HYGIENE" = 1 ] && echo "  hygiene: prune unused anonymous volumes + dangling images before calibration and before every leg attempt"
        echo "  ${PFX}calib: idle_w for bare, ${SAQEF_CALIB_STATES:-of, fn, kn, ow} (3 x 60 s each), no leg"
        if [ -n "$ARM" ]; then
            for leg in "${ARM_LEGS[@]}"; do
                read -r c ls <<< "$leg"
                echo "  ${PFX}tier1ow${c}_${ls}: SAQEF_OW_LOGSTORE=$ls --concurrency $c --repeat $OW_REPEAT --discard-warmup $OW_DISCARD + JVM thread sampler (arm $ARM)"
            done
        elif [ "$WORKLOAD" = cold ]; then
            done_b=$(cold_done_blocks | tr '\n' ' ')
            [ "$PART" = 1 ] || echo "  part $PART: blocks already complete in earlier parts: ${done_b:-none}"
            for leg in "${COLD_LEGS[@]}"; do
                read -r blk p arm <<< "$leg"
                case " $done_b " in *" $blk "*) continue ;; esac
                echo "  ${PFX}${p}_${arm}: $(cold_leg_desc "$p" "$arm")"
            done
        elif [ "$WORKLOAD" = burst ]; then
            for leg in "${BURST_LEGS[@]}"; do
                read -r p arm <<< "$leg"
                b=$(burst_size "$arm")
                if [ -n "$b" ]; then load="SAQEF_BURST=${b}:${BURST_GAP_S} --concurrency $b"; else load="closed loop --concurrency 8"; fi
                if [ "$p" = ow ]; then
                    echo "  ${PFX}${p}_${arm}: $load SAQEF_OW_LOGSTORE=driver --repeat $OW_REPEAT --discard-warmup $OW_DISCARD + JVM thread sampler"
                else
                    echo "  ${PFX}${p}_${arm}: $load --repeat $BURST_REPEAT$([ "$BURST_DISCARD" -gt 0 ] && echo " --discard-warmup $BURST_DISCARD")$([ "$BURST_DEFER" = 1 ] && echo " SAQEF_SAMPLER_DEFER_NAMES=1")"
                fi
            done
        elif [ "$WORKLOAD" = fail ]; then
            for leg in "${W6_LEGS[@]}"; do
                read -r p arm <<< "$leg"
                echo "  ${PFX}${p}_${arm}: w6_$(w6_handler "$arm") $(w6_leg_desc "$p" "$arm")$([ "$p" = ow ] && echo " + JVM thread sampler")"
            done
            [ "$BLOCK" = A2 ] || echo "  half: SAQEF_QPS = 0.5 x the throughput of the same platform's ${PFX}<p>_base leg (skipped if that leg is missing)"
            echo "  restore handlers + rebuild OF/Kn images"
        elif [ "$WORKLOAD" = efee ]; then
            for step in "${EFEE_STEPS[@]}"; do
                read -r kind a b <<< "$step"
                if [ "$kind" = plain ]; then
                    echo "  ${PFX}plain_${a}: io_${EFEE_IO} plain-Docker block (tools/plain_docker.py), c = $EFEE_CONC, --qps $EFEE_RATE, --total $TOTAL, $EFEE_PLAIN_REPEAT runs + 60 s idle probe"
                elif [ "$(efee_short "$a")" = ow ]; then
                    echo "  ${PFX}${a}_${b}: io_${EFEE_IO} SAQEF_QPS=$EFEE_RATE SAQEF_OW_LOGSTORE=$(efee_logstore "$a") --concurrency 1 --repeat $OW_REPEAT --discard-warmup $OW_DISCARD + JVM thread sampler"
                else
                    echo "  ${PFX}${a}_${b}: io_${EFEE_IO} SAQEF_QPS=$EFEE_RATE --concurrency $EFEE_CONC --total $TOTAL --repeat $LIGHT_REPEAT"
                fi
            done
            echo "  restore handlers + rebuild OF/Kn images"
        elif [ "$WORKLOAD" = io ]; then
            for leg in "${IO_LEGS[@]}"; do
                read -r c p arm <<< "$leg"
                if [ "$p" = ow ]; then
                    echo "  ${PFX}c${c}_${p}_${arm}: io_${arm} SAQEF_OW_LOGSTORE=driver --concurrency $c --repeat $OW_REPEAT --discard-warmup $OW_DISCARD + JVM thread sampler"
                else
                    echo "  ${PFX}c${c}_${p}_${arm}: io_${arm} --concurrency $c --repeat $LIGHT_REPEAT"
                fi
            done
            for arm in "${PLAIN_LEGS[@]}"; do
                echo "  ${PFX}plain_${arm}_c1: io_${arm} plain-Docker target (tools/plain_docker.py), c = 1, 5 runs + 60 s idle probe; skipped if the session is past ${PLAIN_DEADLINE_MIN} min"
            done
            echo "  restore handlers + rebuild OF/Kn images"
        elif [ "$WORKLOAD" = memory ]; then
            for leg in "${MEM_LEGS[@]}"; do
                read -r c p arm <<< "$leg"
                if [ "$p" = ow ]; then
                    echo "  ${PFX}c${c}_${p}_${arm}: mem_${arm} (kib=$(mem_kib "$arm")) SAQEF_OW_LOGSTORE=driver --concurrency $c --repeat $OW_REPEAT --discard-warmup $OW_DISCARD + JVM thread sampler"
                else
                    echo "  ${PFX}c${c}_${p}_${arm}: mem_${arm} (kib=$(mem_kib "$arm")) --concurrency $c --repeat $LIGHT_REPEAT"
                fi
            done
            echo "  restore handlers + rebuild OF/Kn images"
        elif [ -n "$AMEND" ]; then
            for leg in "${AMEND_LEGS[@]}"; do
                read -r sz c p <<< "$leg"
                echo "  ${PFX}${sz}c${c}_${p}: POST body_${sz} --concurrency $c --repeat $LIGHT_REPEAT (amendment $AMEND)"
            done
            echo "  unmeasured: OW execsnoop trace, 64k c=4 (runbook §27.12 a)"
            echo "  restore handlers + rebuild OF/Kn images"
        elif [ "$WORKLOAD" = payload ]; then
            for sz in "${PAYLOAD_SIZES[@]}"; do
                for c in 1 4 8; do for p in of fn kn; do
                    echo "  ${PFX}${sz}c${c}_${p}: POST body_${sz} --concurrency $c --repeat $LIGHT_REPEAT"; done; done
                for c in 1 4 8; do
                    echo "  ${PFX}${sz}ow${c}: POST body_${sz} --concurrency $c --repeat $OW_REPEAT --discard-warmup $OW_DISCARD + JVM thread sampler"; done
            done
            echo "  unmeasured: OW execsnoop trace, 64k c=4, 60 s (runbook §27.12 a)"
            echo "  restore handlers + rebuild OF/Kn images"
        else
            for c in 1 2 4 8; do for p in of fn kn; do
                echo "  ${PFX}tier1c${c}_${p}: --concurrency $c --repeat $LIGHT_REPEAT"; done; done
            for c in 1 4 8; do
                echo "  ${PFX}tier1ow${c}: --concurrency $c --repeat $OW_REPEAT --discard-warmup $OW_DISCARD + JVM thread sampler"; done
        fi
    fi
    echo
    if [ "${#problems[@]}" -eq 0 ]; then echo "PRE-FLIGHT OK"; exit 0; fi
    echo "PRE-FLIGHT: ${#problems[@]} problem(s). Graphical-session/interactive application problems are expected"
    echo "while you are still at the desktop: the real run WAITS for those to clear."
    exit 1
fi

ARCHIVED=""
stopped_amendment && ARCHIVED=$(archive_stopped)
mkdir -p "$SESS"
exec >> "$SESS/session.log" 2>&1
[ -n "$ARCHIVED" ] && echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] earlier stopped attempt archived to $ARCHIVED (not used, §33)"
say "final session start (workload $WORKLOAD), repo $REPO"
SESSION_T0=$(date +%s)
# Safety net 1: whatever happens from here -- normal end, abort, crash, or being
# killed by the RuntimeMaxSec watchdog go.sh sets -- the desktop comes back.
restore_handlers() {
    [ "$WORKLOAD" = cpu ] || [ "$WORKLOAD" = burst ] || [ "$WORKLOAD" = cold ] && return 0
    # Never rebuild after a failed restore: that bakes the swapped handlers into the images.
    if bash "$REPO/tools/workload.sh" restore; then
        bash "$REPO/tools/workload.sh" build || true
    else
        say "ERROR: handler restore failed -- images NOT rebuilt; next pre-flight will refuse to start"
    fi
}
restore_gui() {
    [ "$RESTORE_GUI" = 1 ] || return 0
    restore_apt_timers
    systemctl stop saqef-guard.timer 2>/dev/null || true
    systemctl stop --no-block saqef-screen 2>/dev/null || true
    systemctl start --no-block display-manager || true
}
trap 'rc=$?; say "session exiting (rc=$rc); restoring handlers and desktop"; restore_handlers; restore_gui' EXIT
trap 'say "session terminated by signal"; exit 143' TERM INT HUP
if ! wait_for_box; then
    preflight
    say "ABORT: box never became headless/free of interactive applications/Knative-Ready within ${WAIT_HEADLESS_S}s"
    exit 3
fi
preflight
if [ "${#problems[@]}" -ne 0 ]; then
    say "ABORT: pre-flight failed (${#problems[@]} problem(s)); nothing measured"
    exit 4
fi
if [ "$WORKLOAD" = payload ]; then
    say ">>> swap handlers to the payload echo"
    bash "$REPO/tools/workload.sh" swap payload || { say "ABORT: handler swap failed"; exit 6; }
fi
if [ "$WORKLOAD" = efee ]; then
    export FN_DISABLE_READONLY_ROOTFS=1
    say "Fn: FN_DISABLE_READONLY_ROOTFS=1 for the whole session (as W5)"
    say ">>> swap handlers to io_${EFEE_IO} (runbook §42${AMEND:+, amendment $AMEND})"
    bash "$REPO/tools/workload.sh" swap "io_${EFEE_IO}" || { say "ABORT: handler swap failed"; exit 6; }
fi
say ">>> rebuild OF/Kn images from the working-tree handlers"
bash "$REPO/tools/workload.sh" build || { say "ABORT: image build failed"; exit 6; }
if [ "$WORKLOAD" = memory ]; then
    # Both arms end to end on every platform before anything is measured: catches a handler
    # that does not deploy, an OOM at 128 MiB resident, or a stale image serving the other arm.
    for arm in cache dram; do
        say ">>> W2 probe: arm mem_${arm} (kib=$(mem_kib "$arm")) on all 4 platforms"
        bash "$REPO/tools/workload.sh" swap "mem_${arm}" >> "$SESS/probe.log" 2>&1 \
            && bash "$REPO/tools/workload.sh" build >> "$SESS/probe.log" 2>&1 \
            || { say "ABORT: swap/build for mem_${arm} failed -- see $SESS/probe.log"; exit 6; }
        if ! SAQEF_OW_LOGSTORE=driver bash "$REPO/tools/workload.sh" probe-mem "$(mem_kib "$arm")" >> "$SESS/probe.log" 2>&1; then
            say "ABORT: W2 probe failed for mem_${arm} -- see $SESS/probe.log; nothing measured"
            exit 7
        fi
    done
fi
if [ "$WORKLOAD" = fail ]; then
    # The new handler code end to end on every platform of the slot before anything is measured:
    # fail20 (status passed through, error share as designed) and alt (both call kinds succeed).
    for arm in fail20 alt; do
        say ">>> W6 probe: arm w6_${arm} on: $W6_PLATS"
        { bash "$REPO/tools/workload.sh" swap "w6_${arm}" && bash "$REPO/tools/workload.sh" build; } >> "$SESS/probe.log" 2>&1 \
            || { say "ABORT: swap/build for w6_${arm} failed -- see $SESS/probe.log"; exit 6; }
        for sp in $W6_PLATS; do
            # Knative spreads calls over 16 pods, each counting its own calls: 200 GETs per phase
            # leave the error share up to ±8 points off by rounding alone, 2000 at most ±0.8 (§38.9)
            probe_n=200; [ "$sp" = kn ] && probe_n=2000
            if ! SAQEF_PROBE_N=$probe_n SAQEF_OW_LOGSTORE=driver bash "$REPO/tools/workload.sh" probe-w6 "$arm" "${LONG[$sp]}" >> "$SESS/probe.log" 2>&1; then
                say "ABORT: W6 probe failed for w6_${arm} on ${LONG[$sp]} -- see $SESS/probe.log; nothing measured"
                exit 7
            fi
        done
    done
fi
IO_NO_DISK=""
if [ "$WORKLOAD" = io ]; then
    export FN_DISABLE_READONLY_ROOTFS=1
    say "Fn: FN_DISABLE_READONLY_ROOTFS=1 for the whole session (§35.1)"
    # The new arms end to end on every platform before anything is measured (spin and sleep:
    # the CPU-bound loop and §35.1's probe). Per platform, so the disk rule can drop one.
    for arm in disk mixed; do
        say ">>> W5 probe: arm io_${arm} on: $IO_PLATS"
        { bash "$REPO/tools/workload.sh" swap "io_${arm}" && bash "$REPO/tools/workload.sh" build; } >> "$SESS/probe.log" 2>&1 \
            || { say "ABORT: swap/build for io_${arm} failed -- see $SESS/probe.log"; exit 6; }
        for sp in $IO_PLATS; do
            p="${LONG[$sp]}"
            out=$(SAQEF_OW_LOGSTORE=driver bash "$REPO/tools/workload.sh" probe-io "$arm" "$p" 2>&1)
            rc=$?
            echo "$out" >> "$SESS/probe.log"
            if [ "$rc" != 0 ]; then
                say "ABORT: W5 probe failed for io_${arm} on $p -- see $SESS/probe.log; nothing measured"
                exit 7
            fi
            if [ "$arm" = disk ] && grep -q "WARN: fsync looks like a no-op" <<<"$out"; then
                IO_NO_DISK="$IO_NO_DISK $p"
                say "    $p: disk write does not reach the disk -> excluded from the disk arm (§36 rule 3)"
            fi
        done
    done
    echo "${IO_NO_DISK:- none}" > "$SESS/disk_excluded.txt"
fi
if [ "$WORKLOAD" = payload ]; then
    BODIES="$SESS/bodies"
    bash "$REPO/tools/workload.sh" bodies "$BODIES"
    say ">>> payload probe: every platform must echo every body (catches size limits before any leg)"
    if ! bash "$REPO/tools/workload.sh" probe "$BODIES" >> "$SESS/probe.log" 2>&1; then
        say "ABORT: payload probe failed -- see $SESS/probe.log; nothing measured"
        exit 7
    fi
fi
box_hygiene "before calibration"
snapshot_box pre
printf 'ts_utc\tstamp\tplatform\tattempt\trc\tgates_ok\tshare_pct\trps\tpkg_temp_start_C\tpkg_temp_end_C\n' > "$CKPT"


# Calibrate all five stack states in the current (headless) state, with no leg:
# --platforms none runs check_preconditions + calibrate_all and measures nothing else.
say ">>> idle_w calibration (bare + ${SAQEF_CALIB_STATES:-all four platforms}, 3 x 60 s each)"
bash "$REPO/tools/run_lock_session.sh" --stamp "${PFX}calib" --platforms none \
    >> "$SESS/calibration.log" 2>&1
CAL="$REPO/results/idle_w_calibration/lock_${PFX}calib"
if [ -n "$BLOCK" ] || [ -n "$EFEE_AMEND_PLATS" ]; then
    # a W5 / W6 slot (or §42.8) calibrated only bare + its own platforms; only those values are passed on
    IW=(--skip-idle-calib --idle-w-source "$CAL")
    for sp in ${EFEE_AMEND_PLATS:-${W6_PLATS:-$IO_PLATS}}; do
        w=$(read_calib "$CAL" "${LONG[$sp]}") || { say "ABORT: idle_w calibration incomplete in $CAL (${LONG[$sp]}) -- no energy number would be valid"; exit 5; }
        IW+=("--idle-w-$sp" "$w")
    done
    say "idle_w (this slot${BLOCK:+, block $BLOCK}${AMEND:+, amendment $AMEND}): ${IW[*]:3} bare=$(read_calib "$CAL" bare 2>/dev/null)"
else
if ! W_OF=$(read_calib "$CAL" openfaas) || ! W_FN=$(read_calib "$CAL" fn) \
   || ! W_KN=$(read_calib "$CAL" knative) || ! W_OW=$(read_calib "$CAL" openwhisk); then
    say "ABORT: idle_w calibration incomplete in $CAL -- no energy number would be valid"
    exit 5
fi
say "idle_w (this session): of=$W_OF fn=$W_FN kn=$W_KN ow=$W_OW bare=$(read_calib "$CAL" bare 2>/dev/null)"
IW=(--skip-idle-calib --idle-w-source "$CAL" --idle-w-of "$W_OF" --idle-w-fn "$W_FN" --idle-w-kn "$W_KN" --idle-w-ow "$W_OW")
fi

failed=0
if [ -n "$ARM" ]; then
    say "=== arm $ARM: ${#ARM_LEGS[@]} OpenWhisk leg(s), CPU-bound, same protocol as final_ OW legs"
    for leg in "${ARM_LEGS[@]}"; do
        read -r c ls <<< "$leg"
        dur=300; [ "$c" = 1 ] && dur=420
        export SAQEF_OW_LOGSTORE="$ls"
        say "    OW activation log store for this leg: $ls"
        run_one "${PFX}tier1ow${c}_${ls}" ow openwhisk --concurrency "$c" --repeat "$OW_REPEAT" \
            --discard-warmup "$OW_DISCARD" --ow-duration "$dur" "${IW[@]}" \
            || failed=$((failed + 1))
        unset SAQEF_OW_LOGSTORE
    done
elif [ -n "$AMEND" ] && [ "$WORKLOAD" = payload ]; then
    say "=== amendment $AMEND: ${#AMEND_LEGS[@]} leg(s), same protocol as the main session"
    for leg in "${AMEND_LEGS[@]}"; do
        read -r sz c p <<< "$leg"
        export SAQEF_BODY_FILE="$BODIES/body_${sz}.txt"
        run_one "${PFX}${sz}c${c}_${p}" "$p" "${LONG[$p]}" --concurrency "$c" --repeat "$LIGHT_REPEAT" "${IW[@]}" \
            || failed=$((failed + 1))
    done
fi
if [ "$WORKLOAD" = cold ]; then
    done_b=" $(cold_done_blocks | tr '\n' ' ') "
    say "=== W4 cold start (runbook §32), part $PART: blocks already complete earlier:${done_b}"
    : > "$SESS/block_done.txt"
    for leg in "${COLD_LEGS[@]}"; do
        read -r blk p arm <<< "$leg"
        case "$done_b" in *" $blk "*) continue ;; esac
        say "    $blk $arm: $(cold_leg_desc "$p" "$arm")"
        cold_leg_export "$p" "$arm"
        # shellcheck disable=SC2046
        run_one "${PFX}${p}_${arm}" "$p" "${LONG[$p]}" $(cold_leg_args "$p" "$arm") "${IW[@]}" \
            || failed=$((failed + 1))
        cold_leg_unset
        # run_one returns (passed, or failed twice = missing) unless the power guard exits the
        # session; a block whose last leg has returned is complete.
        last=$(printf '%s\n' "${COLD_LEGS[@]}" | awk -v b="$blk" '$1 == b' | tail -1)
        [ "$leg" = "$last" ] && { echo "$blk" >> "$SESS/block_done.txt"; say "    block $blk complete"; }
    done
elif [ "$WORKLOAD" = burst ]; then
    [ -n "$AMEND" ] && say "=== amendment $AMEND (runbook §31.13, §31.15): Fn's missing legs only, --repeat $BURST_REPEAT --discard-warmup $BURST_DISCARD, SAQEF_SAMPLER_DEFER_NAMES=$BURST_DEFER"
    say "=== W3 burst: ${#BURST_LEGS[@]} legs, steady / b100 / b500 per platform, gap ${BURST_GAP_S}s, OW with the driver log store"
    for leg in "${BURST_LEGS[@]}"; do
        read -r p arm <<< "$leg"
        b=$(burst_size "$arm")
        if [ -n "$b" ]; then export SAQEF_BURST="${b}:${BURST_GAP_S}"; conc="$b"
        else unset SAQEF_BURST; conc=8; fi
        say "    arrival pattern for this leg: $arm (SAQEF_BURST=${SAQEF_BURST:-unset}, concurrency $conc)"
        if [ "$p" = ow ]; then
            export SAQEF_OW_LOGSTORE=driver
            run_one "${PFX}${p}_${arm}" ow openwhisk --concurrency "$conc" --repeat "$OW_REPEAT" \
                --discard-warmup "$OW_DISCARD" --ow-duration 300 "${IW[@]}" \
                || failed=$((failed + 1))
            unset SAQEF_OW_LOGSTORE
        else
            dw=(); [ "$BURST_DISCARD" -gt 0 ] && dw=(--discard-warmup "$BURST_DISCARD")
            [ "$BURST_DEFER" = 1 ] && export SAQEF_SAMPLER_DEFER_NAMES=1
            run_one "${PFX}${p}_${arm}" "$p" "${LONG[$p]}" --concurrency "$conc" --repeat "$BURST_REPEAT" "${dw[@]}" "${IW[@]}" \
                || failed=$((failed + 1))
        fi
        unset SAQEF_BURST SAQEF_SAMPLER_DEFER_NAMES
    done
elif [ "$WORKLOAD" = fail ]; then
    say "=== W6 failures, overload, half load, mixed traffic (runbook §38): ${#W6_LEGS[@]} legs on: $W6_PLATS"
    for leg in "${W6_LEGS[@]}"; do
        read -r p arm <<< "$leg"
        h=$(w6_handler "$arm") qps=""
        if [ "$arm" = half ]; then
            if ! base_rps=$(leg_rps "${PFX}${p}_base" "${LONG[$p]}"); then
                say "    ${PFX}${p}_half: skipped, ${PFX}${p}_base is missing (§38 rule 4)"; continue
            fi
            qps=$(python3 -c 'import sys; print(round(0.5 * float(sys.argv[1]), 1))' "$base_rps")
            say "    half load: 0.5 x ${base_rps} rps (${PFX}${p}_base) = SAQEF_QPS ${qps}"
        fi
        if [ "$(bash "$REPO/tools/workload.sh" w6-variant 2>/dev/null)" != "$h" ]; then
            if ! { bash "$REPO/tools/workload.sh" swap "w6_${h}" && bash "$REPO/tools/workload.sh" build; } >> "$SESS/swap.log" 2>&1; then
                say "ABORT: swap/build to w6_${h} failed before ${PFX}${p}_${arm} -- see $SESS/swap.log"
                exit 6
            fi
        fi
        [ "$(bash "$REPO/tools/workload.sh" w6-variant 2>/dev/null)" = "$h" ] \
            || { say "ABORT: handlers are not the w6_${h} arm before ${PFX}${p}_${arm}"; exit 6; }
        w6_leg_export "$p" "$arm" "$qps"
        say "    $arm: handler w6_${h}; $(env | grep -E '^SAQEF_(MIN_SUCCESS_FRAC|QPS|SAMPLER_DEFER_NAMES|OW_LOGSTORE|OW_POOL_MB)=' | sort | tr '\n' ' ')"
        # shellcheck disable=SC2046
        run_one "${PFX}${p}_${arm}" "$p" "${LONG[$p]}" $(w6_leg_args "$p" "$arm") "${IW[@]}" \
            || failed=$((failed + 1))
        w6_leg_unset
    done
elif [ "$WORKLOAD" = io ]; then
    say "=== W5 I/O: ${#IO_LEGS[@]} legs, four arms per platform/c, OW with the driver log store; disk arm excluded on:${IO_NO_DISK:- none}"
    for leg in "${IO_LEGS[@]}"; do
        read -r c p arm <<< "$leg"
        if [ "$arm" = disk ] && [[ " $IO_NO_DISK " == *" ${LONG[$p]} "* ]]; then
            say "    ${PFX}c${c}_${p}_${arm}: skipped (disk arm excluded for ${LONG[$p]}, §36 rule 3)"; continue
        fi
        if [ "$(bash "$REPO/tools/workload.sh" io-variant 2>/dev/null)" != "$arm" ]; then
            if ! { bash "$REPO/tools/workload.sh" swap "io_${arm}" && bash "$REPO/tools/workload.sh" build; } >> "$SESS/swap.log" 2>&1; then
                say "ABORT: swap/build to io_${arm} failed before ${PFX}c${c}_${p}_${arm} -- see $SESS/swap.log"
                exit 6
            fi
        fi
        [ "$(bash "$REPO/tools/workload.sh" io-variant 2>/dev/null)" = "$arm" ] \
            || { say "ABORT: handlers are not the io_${arm} arm before ${PFX}c${c}_${p}_${arm}"; exit 6; }
        export SAQEF_WORKLOAD_VARIANT="io_${arm}" SAQEF_EXPECT_IO="$arm"
        say "    handler arm for this leg: io_${arm}"
        if [ "$p" = ow ]; then
            export SAQEF_OW_LOGSTORE=driver
            dur=300; [ "$c" = 1 ] && dur=420
            run_one "${PFX}c${c}_${p}_${arm}" ow openwhisk --concurrency "$c" --repeat "$OW_REPEAT" \
                --discard-warmup "$OW_DISCARD" --ow-duration "$dur" "${IW[@]}" \
                || failed=$((failed + 1))
            unset SAQEF_OW_LOGSTORE
        else
            run_one "${PFX}c${c}_${p}_${arm}" "$p" "${LONG[$p]}" --concurrency "$c" --repeat "$LIGHT_REPEAT" "${IW[@]}" \
                || failed=$((failed + 1))
        fi
        unset SAQEF_WORKLOAD_VARIANT SAQEF_EXPECT_IO
    done
    # Plain-Docker target (§36.2): descriptive, last, only if the session is on schedule (§36 rule 6).
    for arm in "${PLAIN_LEGS[@]}"; do
        el=$(( $(date +%s) - SESSION_T0 ))
        if [ "$el" -gt $(( PLAIN_DEADLINE_MIN * 60 )) ]; then
            say "    ${PFX}plain_${arm}_c1: skipped, session at $((el / 60)) min > ${PLAIN_DEADLINE_MIN} min (§36 rule 6)"; continue
        fi
        { bash "$REPO/tools/workload.sh" swap "io_${arm}" && bash "$REPO/tools/workload.sh" build; } >> "$SESS/swap.log" 2>&1 \
            || { say "    plain $arm: swap/build failed -- skipped"; continue; }
        box_hygiene "plain_${arm}"
        wait_quiet
        say ">>> plain-Docker target, arm $arm, c = 1"
        python3 "$REPO/tools/plain_docker.py" --arm "$arm" --out "$REPO/results/${PFX}plain_${arm}_c1" \
            >> "$SESS/plain_${arm}.log" 2>&1 \
            && say "    plain $arm: $(tail -1 "$SESS/plain_${arm}.log")" \
            || say "    plain $arm: FAILED -- see $SESS/plain_${arm}.log (descriptive target; no retry)"
    done
elif [ "$WORKLOAD" = efee ]; then
    say "=== energy fee${AMEND:+ (amendment $AMEND)}: ${#EFEE_STEPS[@]} steps ($(printf '%s\n' "${EFEE_STEPS[@]}" | grep -c '^plat') platform legs, $(printf '%s\n' "${EFEE_STEPS[@]}" | grep -c '^plain') plain blocks), io_${EFEE_IO}, c = ${EFEE_CONC}, ${EFEE_RATE} requests/s, ${TOTAL} requests per run"
    [ "$(bash "$REPO/tools/workload.sh" io-variant 2>/dev/null)" = "$EFEE_IO" ] \
        || { say "ABORT: handlers are not the io_${EFEE_IO} arm"; exit 6; }
    export SAQEF_WORKLOAD_VARIANT="io_${EFEE_IO}" SAQEF_EXPECT_IO="$EFEE_IO"
    for step in "${EFEE_STEPS[@]}"; do
        read -r kind a b <<< "$step"
        if [ "$kind" = plain ]; then
            if [ "$(ac_online)" != 1 ] || [ "$(battery_status | cut -d' ' -f1)" = Discharging ]; then
                say "ABORT: power lost before ${PFX}plain_${a} ($(power_state)); nothing more measured"
                exit 8
            fi
            box_hygiene "plain_${a}"
            wait_quiet
            say ">>> plain-Docker block ${PFX}plain_${a} (io_${EFEE_IO}, c = ${EFEE_CONC}, ${EFEE_RATE} requests/s)"
            t0=$(pkg_temp)
            python3 "$REPO/tools/plain_docker.py" --arm "$EFEE_IO" --concurrency "$EFEE_CONC" --qps "$EFEE_RATE" \
                --total "$TOTAL" --repeat "$EFEE_PLAIN_REPEAT" --out "$REPO/results/${PFX}plain_${a}" \
                --note "energy fee plain block (runbook §42)" >> "$SESS/plain_${a}.log" 2>&1
            rc=$?
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(ts)" "${PFX}plain_${a}" plain 1 "$rc" \
                "$([ "$rc" = 0 ] && echo True || echo False)" NA NA "$t0" "$(pkg_temp)" >> "$CKPT"
            if [ "$rc" = 0 ]; then say "    plain ${a}: $(tail -1 "$SESS/plain_${a}.log")"
            else say "    plain ${a}: FAILED rc=$rc -- see $SESS/plain_${a}.log (no retry, §42.4 rule 3)"; fi
        else
            sp=$(efee_short "$a")
            export SAQEF_QPS="$EFEE_RATE"
            if [ "$sp" = ow ]; then
                export SAQEF_OW_LOGSTORE="$(efee_logstore "$a")"
                say "    OW activation log store for this leg: $SAQEF_OW_LOGSTORE"
                run_one "${PFX}${a}_${b}" ow openwhisk --concurrency 1 --repeat "$OW_REPEAT" \
                    --discard-warmup "$OW_DISCARD" --ow-duration 420 "${IW[@]}" \
                    || failed=$((failed + 1))
                unset SAQEF_OW_LOGSTORE
            else
                run_one "${PFX}${a}_${b}" "$sp" "${LONG[$sp]}" --concurrency "$EFEE_CONC" --repeat "$LIGHT_REPEAT" "${IW[@]}" \
                    || failed=$((failed + 1))
            fi
            unset SAQEF_QPS
        fi
    done
    unset SAQEF_WORKLOAD_VARIANT SAQEF_EXPECT_IO
elif [ "$WORKLOAD" = memory ]; then
    say "=== W2 memory: ${#MEM_LEGS[@]} legs, two arms per platform/c, OW with the driver log store"
    for leg in "${MEM_LEGS[@]}"; do
        read -r c p arm <<< "$leg"
        want=$(mem_kib "$arm")
        if [ "$(bash "$REPO/tools/workload.sh" variant 2>/dev/null)" != "$want" ]; then
            if ! { bash "$REPO/tools/workload.sh" swap "mem_${arm}" && bash "$REPO/tools/workload.sh" build; } >> "$SESS/swap.log" 2>&1; then
                say "ABORT: swap/build to mem_${arm} failed before ${PFX}c${c}_${p}_${arm} -- see $SESS/swap.log"
                exit 6
            fi
        fi
        [ "$(bash "$REPO/tools/workload.sh" variant 2>/dev/null)" = "$want" ] \
            || { say "ABORT: handlers are not the mem_${arm} arm before ${PFX}c${c}_${p}_${arm}"; exit 6; }
        export SAQEF_WORKLOAD_VARIANT="mem_${arm}" SAQEF_EXPECT_KIB="$want"
        say "    handler arm for this leg: mem_${arm} (SAQEF_MEM_KIB=$want)"
        if [ "$p" = ow ]; then
            export SAQEF_OW_LOGSTORE=driver
            say "    OW activation log store for this leg: driver (§29.3)"
            dur=300; [ "$c" = 1 ] && dur=420
            run_one "${PFX}c${c}_${p}_${arm}" ow openwhisk --concurrency "$c" --repeat "$OW_REPEAT" \
                --discard-warmup "$OW_DISCARD" --ow-duration "$dur" "${IW[@]}" \
                || failed=$((failed + 1))
            unset SAQEF_OW_LOGSTORE
        else
            run_one "${PFX}c${c}_${p}_${arm}" "$p" "${LONG[$p]}" --concurrency "$c" --repeat "$LIGHT_REPEAT" "${IW[@]}" \
                || failed=$((failed + 1))
        fi
        unset SAQEF_WORKLOAD_VARIANT SAQEF_EXPECT_KIB
    done
elif [ "$WORKLOAD" = payload ]; then
    [ -n "$AMEND" ] || for sz in "${PAYLOAD_SIZES[@]}"; do
        export SAQEF_BODY_FILE="$BODIES/body_${sz}.txt"
        say "=== payload $sz ($SAQEF_BODY_FILE)"
        for c in 1 4 8; do
            for p in of fn kn; do
                run_one "${PFX}${sz}c${c}_${p}" "$p" "${LONG[$p]}" --concurrency "$c" --repeat "$LIGHT_REPEAT" "${IW[@]}" \
                    || failed=$((failed + 1))
            done
        done
        for c in 1 4 8; do
            dur=300; [ "$c" = 1 ] && dur=420
            ow_heap_note "$SAQEF_BODY_FILE" "$OW_REPEAT" "$TOTAL"
            run_one "${PFX}${sz}ow${c}" ow openwhisk --concurrency "$c" --repeat "$OW_REPEAT" \
                --discard-warmup "$OW_DISCARD" --ow-duration "$dur" "${IW[@]}" \
                || failed=$((failed + 1))
        done
    done
    unset SAQEF_BODY_FILE
    # Unmeasured: which processes OpenWhisk spawns per activation (runbook §27.12 a).
    # Its own deploy, after every leg, so the tracer cannot touch a measured window.
    say ">>> OW execsnoop trace (unmeasured, 64k c=4)"
    if python3 "$REPO/saqef" deploy --platform openwhisk >> "$SESS/ow_execsnoop.log" 2>&1; then
        # bpftrace, not execsnoop-bpfcc: BCC cannot compile against kernel 7.0 headers.
        # join(args->argv) records the full command line (runbook 28.9: filename alone
        # showed one /usr/bin/docker per activation but not which subcommand).
        timeout 90 bpftrace -e 'tracepoint:syscalls:sys_enter_execve { time("%H:%M:%S "); printf("%d %d %s ", pid, curtask->real_parent->tgid, comm); join(args->argv); }' \
            > "$SESS/ow_execsnoop.txt" 2>> "$SESS/ow_execsnoop.log" &
        tr_pid=$!
        sleep 10
        hey -n 2000 -c 4 -m POST -T text/plain -D "$BODIES/body_64k.txt" \
            "$(python3 -c "import sys; sys.path.insert(0, '$REPO'); from platforms import get_adapter; print(get_adapter('openwhisk').url)")" \
            >> "$SESS/ow_execsnoop.log" 2>&1
        kill -INT "$tr_pid" 2>/dev/null; wait "$tr_pid" 2>/dev/null
        say "    execsnoop: $(grep -c . "$SESS/ow_execsnoop.txt" 2>/dev/null) lines for 2000 activations"
    else
        say "    OW deploy for the trace failed; skipped"
    fi
    cleanup_platform openwhisk
elif [ -z "$ARM" ]; then   # an arm runs only its own legs, never the whole CPU corpus
for c in 1 2 4 8; do
    for p in of fn kn; do
        run_one "${PFX}tier1c${c}_${p}" "$p" "${LONG[$p]}" --concurrency "$c" --repeat "$LIGHT_REPEAT" "${IW[@]}" \
            || failed=$((failed + 1))
    done
done
for c in 1 4 8; do
    dur=300; [ "$c" = 1 ] && dur=420
    run_one "${PFX}tier1ow${c}" ow openwhisk --concurrency "$c" --repeat "$OW_REPEAT" \
        --discard-warmup "$OW_DISCARD" --ow-duration "$dur" "${IW[@]}" \
        || failed=$((failed + 1))
done
fi

say "final session done: $failed leg(s) failed twice. Checkpoint: $CKPT"
echo "failed_legs=$failed" > "$SESS/DONE"
snapshot_box post
exit 0   # the EXIT trap restores the desktop
