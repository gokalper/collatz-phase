#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════
#  collatz_run.sh
#  Safe analysis suite for Apple M1 — respects thermal limits
#
#  Usage:
#    chmod +x collatz_run.sh
#    ./collatz_run.sh
#    ./collatz_run.sh --quick      # lighter pass, ~2 min
#    ./collatz_run.sh --full       # heavier pass, ~10 min
#    ./collatz_run.sh --mode sweep # single mode only
# ═══════════════════════════════════════════════════════════════════

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SIM_DIR="$SCRIPT_DIR"
BINARY="$SIM_DIR/target/release/collatz_sim"
LOG_DIR="$SCRIPT_DIR/results"
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
LOG_FILE="$LOG_DIR/run_$TIMESTAMP.txt"

# M1 has 8 cores (4 perf + 4 efficiency) — cap at 4 to stay cool
MAX_THREADS=4

# Mode flag
MODE="all"
PROFILE="medium"

for arg in "$@"; do
  case $arg in
    --quick)  PROFILE="quick"  ;;
    --full)   PROFILE="full"   ;;
    --mode)   shift; MODE="$1" ;;
    --help)
      echo "Usage: $0 [--quick] [--full] [--mode single|sweep|adversarial]"
      exit 0 ;;
  esac
done

# ── Colours ───────────────────────────────────────────────────────
BOLD="\033[1m"
DIM="\033[2m"
GREEN="\033[32m"
YELLOW="\033[33m"
CYAN="\033[36m"
RED="\033[31m"
RESET="\033[0m"

header() { echo -e "\n${BOLD}${CYAN}▶  $1${RESET}"; }
ok()     { echo -e "  ${GREEN}✓${RESET}  $1"; }
warn()   { echo -e "  ${YELLOW}⚠${RESET}  $1"; }
info()   { echo -e "  ${DIM}$1${RESET}"; }
fail()   { echo -e "  ${RED}✗${RESET}  $1"; exit 1; }

# ── Thermal safety — check CPU temp before heavy work ────────────
check_thermal() {
  # powermetrics requires sudo — skip gracefully if not available
  if command -v sudo &>/dev/null && sudo -n powermetrics --help &>/dev/null 2>&1; then
    local temp
    temp=$(sudo powermetrics -n 1 -i 500 --samplers cpu_power 2>/dev/null \
           | grep -i "CPU die temperature" | awk '{print $NF}' | tr -d 'C' || echo "0")
    if (( $(echo "$temp > 85" | bc -l 2>/dev/null || echo 0) )); then
      warn "CPU at ${temp}°C — throttling to 2 threads and shorter runs"
      MAX_THREADS=2
      return 1
    fi
  fi
  return 0
}

# ── Pause between runs to let M1 breathe ─────────────────────────
cool_down() {
  local secs="${1:-3}"
  info "cooling down ${secs}s..."
  sleep "$secs"
}

# ── Build ─────────────────────────────────────────────────────────
build() {
  header "Building (release mode, LTO)"
  cd "$SIM_DIR"

  if [[ ! -f Cargo.toml ]]; then
    fail "Cargo.toml not found in $SIM_DIR — run this script from the collatz_sim directory"
  fi

  # Limit parallel codegen units to avoid linker memory spike on M1
  CARGO_BUILD_JOBS=$MAX_THREADS cargo build --release 2>&1 | tail -5
  ok "binary at $BINARY"
}

# ── Run with timeout + output capture ────────────────────────────
run_timed() {
  local label="$1"
  local timeout_secs="$2"
  shift 2
  local cmd=("$BINARY" "$@")

  header "$label"
  info "cmd: ${cmd[*]}"
  info "timeout: ${timeout_secs}s"
  echo ""

  local start
  start=$(date +%s)

  # timeout(1) is gtimeout on macOS — install via: brew install coreutils
  local timeout_bin="timeout"
  if ! command -v timeout &>/dev/null; then
    if command -v gtimeout &>/dev/null; then
      timeout_bin="gtimeout"
    else
      warn "timeout not found — install with: brew install coreutils"
      warn "running without timeout guard"
      timeout_bin=""
    fi
  fi

  if [[ -n "$timeout_bin" ]]; then
    $timeout_bin "$timeout_secs" "${cmd[@]}" 2>&1 | tee -a "$LOG_FILE" || {
      local rc=$?
      if [[ $rc -eq 124 ]]; then
        warn "run hit ${timeout_secs}s limit — partial results logged"
      fi
    }
  else
    "${cmd[@]}" 2>&1 | tee -a "$LOG_FILE"
  fi

  local elapsed=$(( $(date +%s) - start ))
  ok "done in ${elapsed}s"
}

# ═══════════════════════════════════════════════════════════════════
#  Test suite definitions
# ═══════════════════════════════════════════════════════════════════

# Steps and ranges scaled to profile
case $PROFILE in
  quick)
    SINGLE_STEPS=200000
    SWEEP_STEPS=50000
    ADV_RANGE=100000
    ADV_STEPS=10000
    TIMEOUT_SINGLE=30
    TIMEOUT_SWEEP=45
    TIMEOUT_ADV=60
    ;;
  full)
    SINGLE_STEPS=5000000
    SWEEP_STEPS=500000
    ADV_RANGE=5000000
    ADV_STEPS=100000
    TIMEOUT_SINGLE=120
    TIMEOUT_SWEEP=180
    TIMEOUT_ADV=300
    ;;
  *)  # medium
    SINGLE_STEPS=1000000
    SWEEP_STEPS=150000
    ADV_RANGE=500000
    ADV_STEPS=30000
    TIMEOUT_SINGLE=60
    TIMEOUT_SWEEP=90
    TIMEOUT_ADV=120
    ;;
esac

run_suite() {

  # ── Test 1: a=1 — deterministic contraction (a < 2) ──────────
  # Theorem 5.1 case (1): bits should drop monotonically to zero.
  # Watch: empirical_drift stays firmly negative, bits trend down.
  run_timed \
    "Test 1 — a=1, deterministic contraction (Theorem 5.1 case 1)" \
    $TIMEOUT_SINGLE \
    single 1 9999999999999999999999 $SINGLE_STEPS

  cool_down 4

  # ── Test 2: a=3, classical Collatz — expansion-allowed ────────
  # Theorem 5.1 case (2): theorem_Δ > 0 but empirical_Δ < 0.
  # This is the key observation: probabilistic contraction dominates
  # inside the expansion-allowed regime — ergodicity is doing work.
  run_timed \
    "Test 2 — a=3, classical Collatz (expansion-allowed regime)" \
    $TIMEOUT_SINGLE \
    single 3 31337133713371337133713371 $SINGLE_STEPS

  cool_down 4

  # ── Test 3: a=3, famous hard starting number ──────────────────
  # 837799 is the smallest number with stopping time > 100 steps.
  # Tests forcing on a number with known long trajectory.
  run_timed \
    "Test 3 — a=3, start=837799 (known long trajectory)" \
    $TIMEOUT_SINGLE \
    single 3 837799 $SINGLE_STEPS

  cool_down 4

  # ── Test 4: a=5 — well inside expansion-allowed ───────────────
  # theorem_Δ ≈ +1.32 — much larger than a=3.
  # Empirical drift should also be positive here — trajectories can escape.
  # Contrast with a=3 where ergodicity pulls it back.
  run_timed \
    "Test 4 — a=5, deep expansion-allowed regime" \
    $TIMEOUT_SINGLE \
    single 5 27 $SINGLE_STEPS

  cool_down 5

  # ── Test 5: Phase sweep — the phase boundary table ────────────
  # This is the clearest visual proof of Theorem 5.1.
  # Watch theorem_Δ flip sign at a=2.
  # Watch empirical_Δ for a=3: negative despite positive theorem_Δ.
  run_timed \
    "Test 5 — Phase sweep across multipliers (Theorem 5.1 boundary)" \
    $TIMEOUT_SWEEP \
    sweep

  cool_down 5

  # ── Test 6: Adversarial hunt — a=3 ───────────────────────────
  # Multi-threaded search for worst-case (low-v2) trajectories.
  # If no trajectory sustains positive drift: supports ergodicity.
  # Uses MAX_THREADS to stay within M1 thermal budget.
  run_timed \
    "Test 6 — Adversarial hunt, a=3 (ergodicity stress test)" \
    $TIMEOUT_ADV \
    adversarial 3 $ADV_RANGE $ADV_STEPS

  cool_down 3

  # ── Test 7: Cycle Detection — a=5 (The "Failure" Case) ────────
  # Theorem 5.1 warns that expansion is possible.
  # Cycles show that local attractors exist outside of 1.
  run_timed \
    "Test 7 — Cycle Detection, a=5 (revealing non-trivial attractors)" \
    30 \
    cycles 5 10000
}

# ═══════════════════════════════════════════════════════════════════
#  Main
# ═══════════════════════════════════════════════════════════════════

mkdir -p "$LOG_DIR"

echo -e "${BOLD}"
echo "╔══════════════════════════════════════════════════════╗"
echo "║   Collatz Phase Transition — M1 Analysis Suite      ║"
echo "║   Profile: $(printf '%-43s' "$PROFILE")║"
echo "║   Log:     $(printf '%-43s' "results/run_$TIMESTAMP.txt")║"
echo "╚══════════════════════════════════════════════════════╝"
echo -e "${RESET}"

echo "# Collatz sim run $TIMESTAMP  profile=$PROFILE" >> "$LOG_FILE"
echo "# ═══════════════════════════════════════════════" >> "$LOG_FILE"

# Check if we need to build
if [[ ! -f "$BINARY" ]]; then
  build
else
  info "binary already built — skipping (run 'cargo build --release' to rebuild)"
fi

check_thermal || warn "thermal check skipped or elevated — using conservative thread count"

echo ""
info "profile:    $PROFILE"
info "threads:    $MAX_THREADS"
info "single steps: $SINGLE_STEPS"
info "sweep steps:  $SWEEP_STEPS"
info "adv range:    $ADV_RANGE"

echo ""

# Patch thread count into the binary via env — rayon respects RAYON_NUM_THREADS
export RAYON_NUM_THREADS=$MAX_THREADS

case $MODE in
  single)
    run_timed "Single trajectory a=3" $TIMEOUT_SINGLE \
      single 3 31337133713371337 $SINGLE_STEPS
    ;;
  sweep)
    run_timed "Phase sweep" $TIMEOUT_SWEEP sweep
    ;;
  adversarial)
    run_timed "Adversarial hunt a=3" $TIMEOUT_ADV \
      adversarial 3 $ADV_RANGE $ADV_STEPS
    ;;
  all)
    run_suite
    ;;
esac

# ── Summary ───────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}${GREEN}"
echo "╔══════════════════════════════════════════════════════╗"
echo "║  All runs complete                                   ║"
echo "║  Results saved to:                                   ║"
echo "║  $(printf '%-51s' "  results/run_$TIMESTAMP.txt")║"
echo "╚══════════════════════════════════════════════════════╝"
echo -e "${RESET}"

echo ""
echo -e "${BOLD}What to look for in the output:${RESET}"
echo ""
echo -e "  ${CYAN}Test 1 (a=1):${RESET}"
echo "    empirical_drift should be ~ -1.0 throughout"
echo "    bits trend monotonically downward → Theorem 5.1 case (1) ✓"
echo ""
echo -e "  ${CYAN}Test 2/3 (a=3):${RESET}"
echo "    theorem_Δ ≈ +0.585 (positive — expansion allowed)"
echo "    empirical_drift NEGATIVE despite positive theorem_Δ"
echo "    → probabilistic contraction dominates — ergodicity at work"
echo ""
echo -e "  ${CYAN}Test 4 (a=5):${RESET}"
echo "    empirical_drift positive and larger"
echo "    bits grow — no ergodic control, trajectories escape"
echo ""
echo -e "  ${CYAN}Test 5 (sweep):${RESET}"
echo "    theorem_Δ column flips sign exactly at a=2 → phase boundary"
echo "    empirical_Δ for a=3 negative even though theorem_Δ > 0"
echo ""
echo -e "  ${CYAN}Test 6 (adversarial):${RESET}"
echo "    worst drift found should be << theorem_Δ for a=3"
echo "    no sustained escape → consistent with ergodicity claim"
echo ""
echo -e "  ${DIM}Full log at: $LOG_FILE${RESET}"
