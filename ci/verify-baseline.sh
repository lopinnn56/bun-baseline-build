#!/usr/bin/env bash
# Verify that a bun binary runs on an SSSE3-only CPU (Core 2 / Celeron E3200 class:
# SSSE3 yes, SSE4.1 no, SSE4.2 no, POPCNT no, AVX no).
#
# Usage:
#   ./ci/verify-baseline.sh ~/.local/share/magpie-native/bun
#   QEMU=/path/to/qemu-x86_64 QEMU_CPU=core2duo ./ci/verify-baseline.sh ./bun
#
# Exit 0 = passes. Exit 1 = cannot run on the target class.
#
# Why core2duo and not Penryn: qemu's `Penryn` model grants SSE4.1, which Intel
# disabled on Celeron/Pentium-badged Wolfdale parts. `core2duo` (== Conroe-v1)
# gives exactly SSSE3, matching this machine's real /proc/cpuinfo.
set -euo pipefail

# The gate self-test deliberately crashes a probe binary; no core dumps wanted.
ulimit -c 0 2>/dev/null || true

BUN="${1:-}"
if [ -z "$BUN" ]; then
  echo "usage: $0 <path-to-bun>" >&2
  exit 2
fi
if [ ! -x "$BUN" ]; then
  echo "ERROR: not executable: $BUN" >&2
  exit 2
fi

QEMU_CPU="${QEMU_CPU:-core2duo}"
QEMU="${QEMU:-}"
if [ -z "$QEMU" ]; then
  QEMU="$(command -v qemu-x86_64-static || command -v qemu-x86_64 || true)"
fi
# Local convenience: this repo's own qemu-static build.
if [ -z "$QEMU" ] && [ -x "$HOME/.local/opt/qemu-static/root/usr/bin/qemu-x86_64" ]; then
  QEMU="$HOME/.local/opt/qemu-static/root/usr/bin/qemu-x86_64"
fi

echo "=== target: $BUN ==="
file "$BUN"
ls -lh "$BUN" | awk '{print "size:", $5}'
if command -v sha256sum >/dev/null; then sha256sum "$BUN"; fi

fail=0

echo
echo "=== 1. static: post-SSSE3 mnemonics (informational, sampled) ==="
# Full disassembly of a 140 MB binary takes minutes; a window of .text is enough to
# show the flavour. Nonzero counts are expected: Highway and friends keep
# runtime-dispatched paths, and only the runtime gate proves they are never taken.
if command -v objdump >/dev/null && command -v readelf >/dev/null; then
  read -r TEXT_VADDR TEXT_SIZE <<<"$(readelf -SW "$BUN" 2>/dev/null \
    | awk '$2==".text"{print "0x"$4, "0x"$6; exit}')"
  if [ -n "${TEXT_VADDR:-}" ] && [ "${TEXT_SIZE:-0x0}" != "0x0" ]; then
    START=$((TEXT_VADDR))
    TEXT_SIZE=$((TEXT_SIZE))
    WINDOW=$((0x800000))                 # 8 MiB of .text
    [ "$TEXT_SIZE" -lt "$WINDOW" ] && WINDOW=$TEXT_SIZE
    END=$((START + WINDOW))
    PCT=$(awk -v a="$WINDOW" -v b="$TEXT_SIZE" 'BEGIN{ if (b>0) printf "%.1f", 100*a/b; else printf "0.0" }')
    printf 'scanning .text %#x..%#x of %#x bytes (%s%%)\n' "$START" "$END" "$TEXT_SIZE" "$PCT"
    echo -n "SSE4.2/popcnt mnemonics: "
    objdump -d -j .text --start-address="$START" --stop-address="$END" "$BUN" 2>/dev/null \
      | grep -cE '\b(popcnt|pcmpistri|pcmpestri|pcmpgtq|crc32|ptest)\b' || true
    echo -n "AVX mnemonics:           "
    objdump -d -j .text --start-address="$START" --stop-address="$END" "$BUN" 2>/dev/null \
      | grep -cE '\bv[a-z0-9]+\s+%[yz]mm' || true
  else
    echo "could not locate .text, static scan skipped"
  fi
else
  echo "objdump/readelf missing, static scan skipped"
fi

if [ -z "$QEMU" ]; then
  echo
  echo "WARN: no qemu-x86_64 found -- runtime gate skipped."
  echo "      Install qemu-user (pacman -S qemu-user-static / apt install qemu-user)"
  echo "      to get a real verdict."
  exit 0
fi

echo
echo "=== 2. runtime gate: qemu -cpu $QEMU_CPU (SSSE3 only) ==="
echo "--- --version ---"
if "$QEMU" -cpu "$QEMU_CPU" "$BUN" --version; then
  echo "PASS: --version"
else
  echo "FAIL: binary needs instructions this CPU class lacks"
  fail=1
fi

echo "--- JS smoke (utf8 / regex / json / hash / crypto) ---"
SMOKE='
const big = JSON.stringify({a:[1,2,3],s:"中文-ü-🙂",n:1234567});
const back = JSON.parse(big);
const m = "abc汉字def".match(/[\u4e00-\u9fa5]+/gu);
const enc = new TextEncoder().encode("utf8 压力测试 🙂");
const dec = new TextDecoder().decode(enc);
const h = Bun.hash("payload");
const g = new Bun.CryptoHasher("sha256").update("payload").digest("hex");
const b64 = Buffer.from("hello 世界").toString("base64");
if (back.n !== 1234567) throw new Error("json");
if (m[0] !== "汉字") throw new Error("regex");
if (dec !== "utf8 压力测试 🙂") throw new Error("utf8");
if (!/^[0-9a-f]{64}$/.test(g)) throw new Error("sha256");
if (b64.length < 8) throw new Error("base64");
console.log("SMOKE OK hash=" + h + " sha256=" + g.slice(0,12) + " b64=" + b64);
'
if "$QEMU" -cpu "$QEMU_CPU" "$BUN" -e "$SMOKE"; then
  echo "PASS: JS smoke"
else
  echo "FAIL: JS smoke"
  fail=1
fi

echo
echo "=== 3. sanity: the gate itself rejects SSE4.1/SSE4.2 ==="
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
if command -v clang >/dev/null || command -v gcc >/dev/null; then
  CC=$(command -v clang || command -v gcc)
  cat > "$TMP/pc.c" <<'EOF'
int main(int argc,char**argv){ volatile unsigned long v=(unsigned long)argc+0x1234567;
  return __builtin_popcountl(v)&1; }
EOF
  if "$CC" -O2 -mpopcnt "$TMP/pc.c" -o "$TMP/pc" 2>/dev/null; then
    # A subshell that nulls its own stderr keeps the "Illegal instruction" job
    # message (and any core-dump note) out of the output. A trailing no-op is not
    # enough: bash exec-optimises single-command subshells and the parent reaps.
    if ( exec 2>/dev/null; "$QEMU" -cpu "$QEMU_CPU" "$TMP/pc" >/dev/null 2>&1 ); then
      echo "FAIL: gate is too permissive -- a popcnt binary ran under -cpu $QEMU_CPU"
      fail=1
    else
      echo "PASS: gate rejects SSE4.2/popcnt as expected"
    fi
  else
    echo "skip: compiler could not build the popcnt probe"
  fi
else
  echo "skip: no compiler available for the gate self-test"
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "RESULT: PASS -- this bun runs without SSE4.1/SSE4.2/AVX"
else
  echo "RESULT: FAIL"
fi
exit "$fail"
