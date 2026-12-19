#!/usr/bin/env bash
# Build bun for x86-64 baseline / Core 2 (Penryn-class) inside an Arch Linux container.
#
# Arch targets x86-64 (v1) for all packages, so the statically-linked libstdc++
# is AVX-free -- unlike Ubuntu 24.04/26.04 whose static libstdc++ is x86-64-v3.
#
# Knobs (all optional, set by the workflow):
#   MARCH   core2 (default) | x86-64
#           core2 = SSSE3 (every Core 2 has it; matches Celeron/Pentium Wolfdale,
#           which Intel shipped WITHOUT SSE4.1). x86-64 = SSE2 only, the old default.
#   LTO     off (default) | on
#   JOBS    make/ninja parallelism (default: nproc)
#   CCACHE  on (default) | off
#
# Output: /work/bun/dist/{bun, SHA256SUMS} -- stripped, ready to ship.
set -euxo pipefail

MARCH="${MARCH:-core2}"
LTO="${LTO:-off}"
PGO="${PGO:-off}"
JOBS="${JOBS:-$(nproc)}"
CCACHE="${CCACHE:-on}"
CCACHE_DIR="${CCACHE_DIR:-/work/.ccache}"
CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-5G}"

# QEMU CPU model used as the correctness gate. Must reject everything above SSSE3:
#   core2duo / Conroe-v1 -> SSSE3, no SSE4.1  (matches Celeron E3200)
#   Penryn               -> has SSE4.1         (too permissive, do not use)
QEMU_CPU="${QEMU_CPU:-core2duo}"

case "$MARCH" in
  core2|x86-64) ;;
  *) echo "ERROR: MARCH must be core2 or x86-64 (got '$MARCH')"; exit 2 ;;
esac
case "$LTO" in
  off|on) ;;
  *) echo "ERROR: LTO must be off or on (got '$LTO')"; exit 2 ;;
esac
case "$PGO" in
  off|on) ;;
  *) echo "ERROR: PGO must be off or on (got '$PGO')"; exit 2 ;;
esac

echo "=== environment ==="
cat /etc/os-release
uname -m
echo "MARCH=$MARCH LTO=$LTO PGO=$PGO JOBS=$JOBS CCACHE=$CCACHE QEMU_CPU=$QEMU_CPU"

echo "=== pacman full sync + deps (Arch is rolling: partial upgrade breaks) ==="
# Reuse a persisted package cache via pacman's own --cachedir. (A bind mount would
# need CAP_SYS_ADMIN, which the default Docker capability set does not grant.)
PACMAN_CACHE_ARGS=()
if [ -d /work/.pacman-cache ]; then
  PACMAN_CACHE_ARGS=(--cachedir /work/.pacman-cache)
  echo "pacman cache: /work/.pacman-cache"
fi
pacman -Syu --noconfirm "${PACMAN_CACHE_ARGS[@]}"
pacman -S --noconfirm --needed "${PACMAN_CACHE_ARGS[@]}" \
  base-devel cmake git go libiconv libtool make pkgconf python rustup sed unzip ruby ruby-erb ruby-rake \
  llvm clang lld ccache nodejs npm binutils icu sqlite bison flex gperf perl ninja \
  which diffutils curl wget xz zstd

# The runtime gate needs qemu-user; package naming differs across Arch revisions.
pacman -S --noconfirm --needed "${PACMAN_CACHE_ARGS[@]}" qemu-user-static \
  || pacman -S --noconfirm --needed "${PACMAN_CACHE_ARGS[@]}" qemu-user \
  || echo "WARN: no qemu-user package; the runtime gate will be skipped"

QEMU_BIN="$(command -v qemu-x86_64-static || command -v qemu-x86_64 || true)"

echo "=== toolchain versions ==="
clang++ --version | head -1
gcc --version | head -1
go version
node --version
ccache --version | head -1

echo "=== rustup init (bun's rust-toolchain.toml installs the pinned nightly itself) ==="
rustup default stable
rustup show

echo "=== bootstrap bun (runs on the modern CI host CPU, not the Core 2 target) ==="
if [ -x "$HOME/.bun/bin/bun" ]; then
  echo "reusing cached bootstrap bun"
else
  curl -fsSL https://bun.com/install | bash
fi
export PATH="$HOME/.bun/bin:$PATH"
bun --version

# ─────────────────────────────────────────────────────────────────────────────
# ccache: masquerade as the compilers so every `clang`/`clang++` on PATH (CMake,
# ninja, WebKit's own build) goes through it. ccache resolves the real compiler
# via CCACHE_PATH, so there is no recursion.
# ─────────────────────────────────────────────────────────────────────────────
if [ "$CCACHE" = "on" ]; then
  mkdir -p /usr/local/lib/ccache-shims "$CCACHE_DIR"
  for c in clang clang++ cc c++ gcc g++; do
    ln -sf /usr/bin/ccache "/usr/local/lib/ccache-shims/$c"
  done
  export PATH="/usr/local/lib/ccache-shims:$PATH"
  export CCACHE_PATH=/usr/bin
  export CCACHE_DIR
  export CCACHE_MAXSIZE
  export CCACHE_COMPILERCHECK=content
  # WebKit's build dir differs per run; don't let the path split the cache.
  export CCACHE_BASEDIR=/work
  export CCACHE_NOHASHDIR=true
  # WebKit recipes embed __DATE__/__TIME__ and rely on header mtimes.
  export CCACHE_SLOPPINESS=time_macros,include_file_mtime,include_file_ctime
  ccache --zero-stats >/dev/null || true
  echo "ccache wired: $(command -v clang) -> $CCACHE_DIR (max $CCACHE_MAXSIZE)"
fi

export CC=clang
export CXX=clang++

echo "=== PREFLIGHT: C++23 present AND static C++ runtime is zero-AVX ==="
cat > /tmp/pf.cpp <<'EOF'
#include <algorithm>
#include <vector>
#include <cstdio>
int main(){ std::vector<int> v{1,2,3}; std::printf("%d\n", std::ranges::contains(v,2)?1:0); return 0; }
EOF
clang++ -std=c++23 -O2 -march=x86-64 -static-libstdc++ -static-libgcc /tmp/pf.cpp -o /tmp/pf
/tmp/pf
n=$(objdump -d /tmp/pf | grep -cE '\bv[a-z0-9]+\s+%[yz]mm' || true)
echo "AVX insns in static-libstdc++ preflight binary: $n"
if [ "$n" -ne 0 ]; then
  echo "ERROR: Arch static C++ runtime contains AVX (not baseline)"; exit 1
fi
echo "PREFLIGHT PASSED: baseline static runtime + C++23 available"

echo "=== sanity: the source tree really carries our -march ==="
if ! grep -q -- "-march=$MARCH" /work/bun/scripts/build/flags.ts; then
  echo "ERROR: scripts/build/flags.ts has no -march=$MARCH -- the patch step did not run"
  grep -n -- '-march=' /work/bun/scripts/build/flags.ts || true
  exit 1
fi

echo "=== BUILD bun (profile=release-local, lto=$LTO, jobs=$JOBS, pgo=$PGO) ==="
# The container runs as root over runner-owned files; without this git refuses to
# read /work/bun ("dubious ownership"), getGitRevision() falls back to "unknown"
# (7 chars) and Rust panics on SHA.split_at(9).
git config --global --add safe.directory '*'
cd /work/bun
git rev-parse HEAD
export BUN_WEBKIT_PATH=/work/WebKit
free -h || true
df -h / || true

# build.ts boolean overrides accept on/off, true/false, yes/no, 1/0.
# --pgo-generate / --pgo-use map to clang's -fprofile-generate/-fprofile-use and
# rustc's -Cprofile-generate/-Cprofile-use, so the same flag reaches bun, JSC and
# the Rust half.
build_bun() { bun scripts/build.ts "$@"; }

if [ "$PGO" = "on" ]; then
  PGO_DIR=/work/pgo
  rm -rf "$PGO_DIR"
  mkdir -p "$PGO_DIR"

  echo "=== PGO pass 1/2: instrumented build ==="
  build_bun \
    --profile=release-local \
    --lto="$LTO" \
    --debug-info=none \
    --build-dir=build/pgo-gen \
    --pgo-generate="$PGO_DIR" \
    -j"$JOBS"
  GEN=build/pgo-gen/bun
  ls -la "$GEN"

  echo "=== PGO training run (instrumented binary writes .profraw) ==="
  # Instrumented builds are several times slower; the script is deliberately short.
  LLVM_PROFILE_FILE="$PGO_DIR/%p-%m.profraw" "$GEN" /work/ci/pgo-train.mjs
  echo "profile files: $(ls -1 "$PGO_DIR"/*.profraw 2>/dev/null | wc -l)"
  ls -la "$PGO_DIR" | head -5

  echo "=== merge profiles ==="
  llvm-profdata merge -sparse "$PGO_DIR"/*.profraw -o "$PGO_DIR/merged.profdata"
  ls -lh "$PGO_DIR/merged.profdata"

  echo "=== PGO pass 2/2: profile-use build ==="
  build_bun \
    --profile=release-local \
    --lto="$LTO" \
    --debug-info=none \
    --build-dir=build/pgo-use \
    --pgo-use="$PGO_DIR/merged.profdata" \
    -j"$JOBS"
  BUILD_DIR=build/pgo-use
else
  build_bun \
    --profile=release-local \
    --lto="$LTO" \
    --debug-info=none \
    --build-dir=build/release-local \
    -j"$JOBS"
  BUILD_DIR=build/release-local
fi

echo "=== BUILD DONE ==="
ls -la "$BUILD_DIR/bun"
file "$BUILD_DIR/bun" || true

# ─────────────────────────────────────────────────────────────────────────────
# VERIFY: static scan (informational) + QEMU runtime gate (hard, fails the build)
# ─────────────────────────────────────────────────────────────────────────────
echo "=== static scan (informational, sampled .text window) ==="
BUN="$BUILD_DIR/bun"
# Full disassembly of a ~140 MB binary costs minutes; a window is enough for flavour.
read -r TEXT_VADDR TEXT_SIZE <<<"$(readelf -SW "$BUN" 2>/dev/null | awk '$2==".text"{print "0x"$4, "0x"$6; exit}')"
if [ -n "${TEXT_VADDR:-}" ]; then
  START=$((TEXT_VADDR)); TEXT_SIZE=$((TEXT_SIZE)); WINDOW=$((0x800000))
  [ "$TEXT_SIZE" -lt "$WINDOW" ] && WINDOW=$TEXT_SIZE
  END=$((START + WINDOW))
  echo -n "SSE4.2 mnemonics: "; objdump -d -j .text --start-address="$START" --stop-address="$END" "$BUN" 2>/dev/null | grep -cE '\b(popcnt|pcmpistri|pcmpestri|pcmpgtq|crc32|ptest)\b' || true
  echo -n "AVX mnemonics:    "; objdump -d -j .text --start-address="$START" --stop-address="$END" "$BUN" 2>/dev/null | grep -cE '\bv[a-z0-9]+\s+%[yz]mm' || true
fi

if [ -n "$QEMU_BIN" ]; then
  echo "=== runtime gate under qemu -cpu $QEMU_CPU (no SSE4.1, no SSE4.2, no AVX) ==="
  # Run inside this container so qemu finds Arch's glibc -- the ABI the binary was
  # linked against. (Doing this on the host with -L / gives false negatives.)
  "$QEMU_BIN" -cpu "$QEMU_CPU" "$BUN" --version
  "$QEMU_BIN" -cpu "$QEMU_CPU" "$BUN" -e '
    const big = JSON.stringify({a:[1,2,3],s:"中文-ü-🙂",n:1234567});
    const back = JSON.parse(big);
    const re = /[\u4e00-\u9fa5]+/gu;
    const m = "abc汉字def".match(re);
    const enc = new TextEncoder().encode("utf8 压力测试 🙂");
    const dec = new TextDecoder().decode(enc);
    const h = Bun.hash("payload");
    if (back.n !== 1234567 || m[0] !== "汉字" || dec !== "utf8 压力测试 🙂") {
      console.error("SMOKE FAILED"); process.exit(1);
    }
    console.log("SMOKE OK hash=" + h + " bytes=" + enc.length);
  '
  echo "RUNTIME GATE PASSED: runs with SSSE3 only"
else
  echo "WARN: qemu not available, runtime gate skipped (static scan only)"
fi

# ─────────────────────────────────────────────────────────────────────────────
# PACKAGE: strip + checksum
# ─────────────────────────────────────────────────────────────────────────────
echo "=== package ==="
rm -rf /work/bun/dist
mkdir -p /work/bun/dist
cp "$BUILD_DIR/bun" dist/bun
chmod 755 dist/bun
before=$(stat -c%s dist/bun)
strip --strip-all dist/bun
after=$(stat -c%s dist/bun)
echo "size: $before -> $after bytes (stripped $(printf '%s' $((before-after))) bytes)"
file dist/bun
(cd dist && sha256sum bun > SHA256SUMS && cat SHA256SUMS)

if [ "$CCACHE" = "on" ]; then
  echo "=== ccache stats ==="
  ccache --show-stats | head -25 || true
fi

echo "=== ALL DONE ==="
