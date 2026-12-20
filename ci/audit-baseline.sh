#!/usr/bin/env bash
# audit-baseline.sh -- gate a built bun on "would this #UD on a Celeron E3200?"
#
# ci/audit-isa.sh sweeps every executable byte and names each instruction that
# the target CPU cannot execute. In a *correct* build those instructions exist:
# they live in the Highway multi-target SIMD kernels (src/jsc/bindings/highway_*),
# which are compiled once per ISA and picked at runtime by CPUID. Everything bun
# itself runs on the baseline path must be SSE2/SSSE3 only.
#
# So this wraps the sweep into a pass/fail with four bounds:
#
#   1. the fatal instructions sit in at most MAX_CLUSTERS contiguous clusters;
#   2. no cluster is bigger than MAX_CLUSTER_BYTES;
#   3. the total stays under MAX_FATAL;
#   4. at most SMALL_CLUSTERS clusters carry fewer than SMALL_HITS hits. A real
#      SIMD kernel is a block of hundreds-to-thousands of vector instructions, so
#      the small clusters in a correct build are a handful of tiny dispatch stubs.
#      A leak of SSE4.2/AVX into ordinary functions produces one-cluster-per-
#      function, i.e. many small clusters, and trips this.
#
# The thresholds are set from two measured binaries (bun 53b49df8, SSE2 target,
# one PGO and one not), not from taste:
#
#                 clusters  largest cluster  fatal     clusters with <20 hits
#   non-PGO            25        623 KiB     97,111            3
#   PGO                35        567 KiB     84,913            5
#
# An earlier version required the first 2.5 MiB of .text to be clean, on the
# assumption that bun's own code sits there. That is false for a PGO build:
# profile-use moves cold code, and the PGO artifact carries a 900-byte AVX-512
# Highway kernel at .text+0x85799. A fixed window cannot express this; the
# cluster bounds can.
#
# Usage: ci/audit-baseline.sh <bun> [--summary FILE] [--report FILE] [--reuse]
# Exit:  0 pass, 1 fail, 2 bad usage/missing tools.
set -uo pipefail

BIN=${1:-}
if [ -z "$BIN" ] || [ ! -f "$BIN" ]; then
  echo "usage: $(basename "$0") <bun> [--summary FILE]" >&2
  exit 2
fi
shift || true

SUMMARY=""
REPORT_FILE=""
REUSE=0
while [ $# -gt 0 ]; do
  case $1 in
    --summary) SUMMARY=${2:-}; shift ;;
    --report) REPORT_FILE=${2:-}; shift ;;
    --reuse) REUSE=1 ;;
    *) echo "audit-baseline: unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

MAX_CLUSTERS=${MAX_CLUSTERS:-48}        # measured: 25 (no PGO), 35 (PGO)
MAX_CLUSTER_BYTES=${MAX_CLUSTER_BYTES:-1048576} # measured: 623 KiB
MAX_FATAL=${MAX_FATAL:-150000}          # measured: 97,111 / 84,913
SMALL_CLUSTERS=${SMALL_CLUSTERS:-10}    # measured: 3 (no PGO), 5 (PGO)
SMALL_HITS=${SMALL_HITS:-20}

HERE=$(cd "$(dirname "$0")" && pwd)
CLEANUP=""
if [ -n "$REPORT_FILE" ]; then
  REPORT=$REPORT_FILE
else
  REPORT=$(mktemp)
  CLEANUP=$REPORT
fi
trap '[ -n "$CLEANUP" ] && rm -f "$CLEANUP"' EXIT

emit() {
  echo "$*"
  [ -n "$SUMMARY" ] && echo "$*" >>"$SUMMARY"
  return 0
}

emit "== ISA audit: $(sha256sum "$BIN" | cut -c1-16)… $(du -h "$BIN" | cut -f1) =="

if [ "$REUSE" = 1 ] && [ -s "$REPORT" ]; then
  echo "-- reusing $REPORT --" >&2
  status=$(sed -n 's/^unallowed_fatal=\([0-9]*\)$/\1/p' "$REPORT" | tail -1)
  [ -n "$status" ] && [ "$status" != 0 ] && status=1
  [ -z "$status" ] && status=1
else
  echo "-- full sweep (this is the slow part; ~30 M instructions) --" >&2
  bash "$HERE/audit-isa.sh" "$BIN" >"$REPORT" 2>&1
  status=$?
fi

fatal=$(sed -n 's/^fatal=\([0-9]*\) warn=[0-9]*$/\1/p' "$REPORT" | head -1)
warn=$(sed -n 's/^fatal=[0-9]* warn=\([0-9]*\)$/\1/p' "$REPORT" | head -1)
fatal=${fatal:-?}
warn=${warn:-?}
emit "full sweep: fatal=$fatal warn=$warn (audit exit $status)"

if [ "$status" -eq 0 ]; then
  emit "RESULT: PASS -- no post-baseline instruction anywhere in the binary"
  exit 0
fi

# "  0xSTART..0xEND  N hits" from the audit's cluster report.
mapfile -t clusters < <(sed -n 's/^  \(0x[0-9a-f]\+\)\.\.\(0x[0-9a-f]\+\)  \([0-9]\+\) hits$/\1 \2 \3/p' "$REPORT")
if [ "${#clusters[@]}" -eq 0 ]; then
  emit "RESULT: FAIL -- audit failed but reported no clusters"
  sed -n '1,40p' "$REPORT" | sed 's/^/  | /'
  exit 1
fi

allowed_bytes=0
too_big=""
small=0
for cluster in "${clusters[@]}"; do
  read -r lo hi hits <<<"$cluster"
  size=$((hi - lo))
  allowed_bytes=$((allowed_bytes + size))
  if [ "$size" -gt "$MAX_CLUSTER_BYTES" ]; then
    too_big="$too_big $lo..$hi(${size}B)"
  fi
  if [ "$hits" -lt "$SMALL_HITS" ]; then
    small=$((small + 1))
  fi
done
emit "dispatched clusters: ${#clusters[@]} (limit $MAX_CLUSTERS), ${allowed_bytes} bytes total, $small small cluster(s) (limit $SMALL_CLUSTERS with <$SMALL_HITS hits)"

fail=0
if [ "${#clusters[@]}" -gt "$MAX_CLUSTERS" ]; then
  emit "FAIL: ${#clusters[@]} clusters > $MAX_CLUSTERS -- post-baseline code is not confined to the Highway kernels"
  fail=1
fi
if [ -n "$too_big" ]; then
  emit "FAIL: cluster too large:$too_big (limit $MAX_CLUSTER_BYTES bytes)"
  fail=1
fi
if [ "$small" -gt "$SMALL_CLUSTERS" ]; then
  emit "FAIL: $small clusters with <$SMALL_HITS hits > $SMALL_CLUSTERS -- looks like instructions leaked into ordinary functions, not kernels"
  fail=1
fi
if [ "$fatal" != "?" ] && [ "$fatal" -gt "$MAX_FATAL" ]; then
  emit "FAIL: $fatal fatal instructions > $MAX_FATAL -- more than dispatched kernels explain"
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  emit "RESULT: FAIL"
  sed -n '/== fatal clusters ==/,/== warnings/p' "$REPORT" | head -40 | sed 's/^/  | /'
  exit 1
fi

emit "RESULT: PASS -- non-baseline code confined to ${#clusters[@]} CPUID-dispatched clusters ($fatal instructions)"
exit 0
