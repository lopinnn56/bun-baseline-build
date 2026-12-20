#!/usr/bin/env bash
# audit-baseline.sh -- gate a built bun on "would this #UD on a Celeron E3200?"
#
# ci/audit-isa.sh sweeps every executable byte and names each instruction that
# the target CPU cannot execute. In a *correct* build those instructions exist:
# they live in the Highway multi-target SIMD kernels (src/jsc/bindings/highway_*),
# which are compiled once per ISA and picked at runtime by CPUID. Everything bun
# itself runs on the baseline path must be SSE2/SSSE3 only.
#
# So this wraps the sweep into a pass/fail with three bounds:
#
#   1. every fatal instruction sits in a small number of contiguous clusters
#      (<= MAX_CLUSTERS), none bigger than MAX_CLUSTER_BYTES;
#   2. the total number of them stays under MAX_FATAL (a leak into bun's own
#      code shows up as tens of thousands of extra hits);
#   3. the first GUARD_BYTES of .text -- where bun's own baseline code lives --
#      contains none at all.
#
# If a future bun (or a bad -march) sprinkles SSE4.2/AVX through the runtime,
# one of those three fails. That is the regression this repo cares about: the
# qemu smoke test only proves the paths it happens to hit are clean.
#
# Usage: ci/audit-baseline.sh <bun> [--summary FILE]
# Exit:  0 pass, 1 fail, 2 bad usage/missing tools.
set -uo pipefail

BIN=${1:-}
if [ -z "$BIN" ] || [ ! -f "$BIN" ]; then
  echo "usage: $(basename "$0") <bun> [--summary FILE]" >&2
  exit 2
fi
shift || true

SUMMARY=""
while [ $# -gt 0 ]; do
  case $1 in
    --summary) SUMMARY=${2:-}; shift ;;
    *) echo "audit-baseline: unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

MAX_CLUSTERS=${MAX_CLUSTERS:-24}
MAX_CLUSTER_BYTES=${MAX_CLUSTER_BYTES:-262144}
MAX_FATAL=${MAX_FATAL:-200000}
GUARD_BYTES=${GUARD_BYTES:-2621440} # 2.5 MiB

HERE=$(cd "$(dirname "$0")" && pwd)
REPORT=$(mktemp)
trap 'rm -f "$REPORT"' EXIT

emit() {
  echo "$*"
  [ -n "$SUMMARY" ] && echo "$*" >>"$SUMMARY"
  return 0
}

emit "== ISA audit: $(sha256sum "$BIN" | cut -c1-16)… $(du -h "$BIN" | cut -f1) =="

echo "-- full sweep (this is the slow part; ~30 M instructions) --" >&2
bash "$HERE/audit-isa.sh" "$BIN" >"$REPORT" 2>&1
status=$?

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
for cluster in "${clusters[@]}"; do
  read -r lo hi _hits <<<"$cluster"
  size=$((hi - lo))
  allowed_bytes=$((allowed_bytes + size))
  if [ "$size" -gt "$MAX_CLUSTER_BYTES" ]; then
    too_big="$too_big $lo..$hi(${size}B)"
  fi
done
emit "dispatched clusters: ${#clusters[@]} (limit $MAX_CLUSTERS), allowed ${allowed_bytes} bytes, largest $(printf '%d' "$MAX_CLUSTER_BYTES") limit"

fail=0
if [ "${#clusters[@]}" -gt "$MAX_CLUSTERS" ]; then
  emit "FAIL: ${#clusters[@]} clusters > $MAX_CLUSTERS -- post-baseline code is not confined to the Highway kernels"
  fail=1
fi
if [ -n "$too_big" ]; then
  emit "FAIL: cluster too large:$too_big"
  fail=1
fi
if [ "$fatal" != "?" ] && [ "$fatal" -gt "$MAX_FATAL" ]; then
  emit "FAIL: $fatal fatal instructions > $MAX_FATAL -- more than dispatched kernels explain"
  fail=1
fi

# Guard window: bun's own code at the front of .text must be baseline-clean.
# objdump -h, not readelf -SW: readelf prints "[" and "12]" as two fields for
# section indices below 10, so field-based parsing of its output is a trap.
read -r text_size text_va <<<"$(objdump -h "$BIN" | awk '$2==".text"{print $3, $4; exit}')"
if [ -n "${text_va:-}" ]; then
  guard=$GUARD_BYTES
  [ "$((16#$text_size))" -lt "$guard" ] && guard=$((16#$text_size))
  lo=$((16#$text_va))
  hi=$((lo + guard))
  printf -v range '0x%x-0x%x' "$lo" "$hi"
  guard_report=$(mktemp)
  bash "$HERE/audit-isa.sh" "$BIN" --range "$range" >"$guard_report" 2>&1
  guard_status=$?
  guard_fatal=$(sed -n 's/^fatal=\([0-9]*\) warn=[0-9]*$/\1/p' "$guard_report" | head -1)
  rm -f "$guard_report"
  emit "guard window .text+0..${guard}B: fatal=${guard_fatal:-?} (exit $guard_status)"
  if [ "$guard_status" -ne 0 ]; then
    emit "FAIL: post-baseline instruction inside bun's own baseline region ($range)"
    fail=1
  fi
fi

if [ "$fail" -ne 0 ]; then
  emit "RESULT: FAIL"
  sed -n '/== fatal clusters ==/,/== warnings/p' "$REPORT" | head -30 | sed 's/^/  | /'
  exit 1
fi

emit "RESULT: PASS -- non-baseline code is confined to ${#clusters[@]} CPUID-dispatched clusters ($fatal instructions), bun's own code is clean"
exit 0
