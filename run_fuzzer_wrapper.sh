#!/bin/sh

set -eu

# Mount points (oss-crs convention):
#   /out        - Built fuzzers
#   /work       - Working directory
#   /artifacts  - Output artifacts (HOST_ARTIFACT_DIR)

HARNESS_NAME="${1:-$OSS_CRS_TARGET_HARNESS}"
echo $HARNESS_NAME

# Output directories (oss-crs structure)
CORPUS_OUT="/artifacts/corpus"
POV_OUT="/artifacts/povs"

libCRS download-build-output build /out
libCRS register-submit-dir pov $POV_OUT
libCRS register-submit-dir seed $CORPUS_OUT
libCRS register-fetch-dir seed $CORPUS_OUT &

mkdir -p "$CORPUS_OUT" "$POV_OUT"

# Seed corpus if exists
SEED_CORPUS="/out/${HARNESS_NAME}_seed_corpus"
if [ -d "$SEED_CORPUS" ]; then
    cp -r "$SEED_CORPUS"/* "$CORPUS_OUT"/ 2>/dev/null || true
fi
# OSS-Fuzz projects ship the seed corpus as a zip next to the harness.
if [ -f "$SEED_CORPUS.zip" ]; then
    unzip -o -q "$SEED_CORPUS.zip" -d "$CORPUS_OUT"
fi

# Same lookup as OSS-Fuzz run_fuzzer: last "dict =" in .options, else <harness>.dict.
dict=""
if [ -f "/out/${HARNESS_NAME}.options" ]; then
    dict=$(sed -n 's/^[[:space:]]*dict[[:space:]]*=[[:space:]]*//p' "/out/${HARNESS_NAME}.options" | tail -1)
fi
if [ -z "$dict" ] && [ -f "/out/${HARNESS_NAME}.dict" ]; then
    dict="${HARNESS_NAME}.dict"
fi
case "$dict" in
    "") ;;
    /*) set -- "$@" "-dict=$dict" ;;
    *) set -- "$@" "-dict=/out/$dict" ;;
esac

# Count CPUs from range string (e.g., "0-7" or "0,2,4-6")
count_cpus() {
    count=0
    for range in $(echo "$1" | tr ',' ' '); do
        case "$range" in
            *-*) count=$((count + ${range#*-} - ${range%-*} + 1)) ;;
            *)   count=$((count + 1)) ;;
        esac
    done
    echo "$count"
}

FORK_JOBS="${FORK_JOBS:-$(count_cpus "${OSS_CRS_CPUSET:-0}")}"

# Capture output to the oss-crs log dir (mounted rw) instead of /dev/null so
# failures stay diagnosable. Falls back to /work if OSS_CRS_LOG_DIR is unset.
LOG_DIR="${OSS_CRS_LOG_DIR:-/work}"
mkdir -p "$LOG_DIR"
STDOUT_LOG="$LOG_DIR/stdout.log"
STDERR_LOG="$LOG_DIR/stderr.log"

# Preflight: ensure the harness binary can actually load
if ! "/out/${HARNESS_NAME}" -help=1 >>"$STDOUT_LOG" 2>>"$STDERR_LOG"; then
    echo "[run_fuzzer_wrapper] FATAL: harness '${HARNESS_NAME}' failed to start; see ${STDERR_LOG}" >&2
    tail -n 20 "$STDERR_LOG" >&2 2>/dev/null || true
    exit 1
fi

# Run libfuzzer in fork mode with crash tolerance. The trailing "|| true" only
# tolerates crash/oom/timeout exits from the fuzzing loop itself; stdout/stderr
# go to the log dir so real failures remain visible.
"/out/${HARNESS_NAME}" \
    "$CORPUS_OUT" \
    -artifact_prefix="${POV_OUT}/" \
    -fork="$FORK_JOBS" \
    -ignore_crashes=1 \
    -ignore_timeouts=1 \
    -ignore_ooms=1 \
    -detect_leaks=0 \
    -close_fd_mask=3 \
    -reload=1 \
    "$@" >>"$STDOUT_LOG" 2>>"$STDERR_LOG" || true
