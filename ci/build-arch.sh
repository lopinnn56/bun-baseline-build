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
#   PGO     off (default) | on   -- two builds + a training run in between
#   PGO_ROUNDS  training rounds for PGO (default: 3)
#   AUDIT   on (default) | off   -- full-sweep ISA audit of the artifact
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
AUDIT="${AUDIT:-on}"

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
  PGO_ROUNDS="${PGO_ROUNDS:-3}"
  rm -rf "$PGO_DIR"
  mkdir -p "$PGO_DIR"

  # bun finishes through quick_exit() (see -Wl,--wrap=quick_exit in bun's
  # flags.ts), and quick_exit runs only the at_quick_exit list — never the
  # atexit hook compiler-rt writes .profraw from. So an instrumented bun exits
  # cleanly and leaves the profile directory empty; that is exactly how run
  # 50561319173 failed. This shim interposes quick_exit/_exit and calls the
  # (hidden, .symtab-only) __llvm_profile_write_file first.
  #
  # Built before the long build so a compiler problem fails in seconds.
  echo "=== build the profile-flush shim ==="
  /usr/bin/clang -shared -fPIC -O2 -Wall -o /tmp/pgo-flush.so /work/ci/pgo-flush.c -ldl
  ls -la /tmp/pgo-flush.so

  echo "=== PGO pass 1/2: instrumented build ==="
  build_bun \
    --profile=release-local \
    --lto="$LTO" \
    --debug-info=none \
    --build-dir=build/pgo-gen \
    --pgo-generate="$PGO_DIR" \
    -j"$JOBS"
  # bun's build links `bun-profile`, then strips a *copy* into `bun`
  # (scripts/build/bun.ts: "the input exe is never stripped in-place"). The
  # stripped `bun` keeps essentially no .symtab -- a shipped bun has ~1.2 k
  # dynamic symbols and nothing else -- and the flush shim below needs .symtab
  # to find compiler-rt's hidden __llvm_profile_write_file. So train the
  # unstripped bun-profile.
  echo "=== build dir ==="
  ls -la build/pgo-gen/ | head -8
  GEN=build/pgo-gen/bun-profile
  if [ ! -x "$GEN" ]; then
    echo "WARN: $GEN not found; falling back to the stripped build/pgo-gen/bun"
    GEN=build/pgo-gen/bun
  fi
  ls -la "$GEN"

  # Fail fast, not 50 minutes of build later at llvm-profdata: is the binary
  # actually instrumented, and can the shim resolve the writer?
  #
  # Dump the symbols to a file first. `nm -a big | grep -q pattern` looks right
  # and is a trap under `set -o pipefail`: grep exits on the first match, nm dies
  # of SIGPIPE, and the pipeline reports failure -- a symbol that *is* present
  # reads as absent. That false negative failed the first run of this check.
  #
  # The section check is strip-proof: instrumentation leaves __llvm_prf_* behind
  # even when every symbol is gone.
  echo "=== instrumentation check on the training binary ==="
  NM_DUMP=/tmp/pgo-gen.nm
  nm -a "$GEN" >"$NM_DUMP" 2>/dev/null || true
  PRF_SECTIONS=$(readelf -SW "$GEN" 2>/dev/null | grep -c '__llvm_prf' || true)
  PROFILE_SYMS=$(grep -c '__llvm_profile' "$NM_DUMP" || true)
  echo "symbols: $(wc -l <"$NM_DUMP"); profile sections: $PRF_SECTIONS; profile symbols: $PROFILE_SYMS"
  if [ "$PRF_SECTIONS" -eq 0 ]; then
    echo "ERROR: $GEN has no __llvm_prf_* sections -- it is not instrumented."
    echo "       -fprofile-generate never made it into the built binary; check"
    echo "       scripts/build/flags.ts ('PGO (compile-side)' / 'PGO (link-side)')."
    exit 1
  fi
  if [ "$PROFILE_SYMS" -eq 0 ]; then
    echo "ERROR: $GEN is instrumented but has no .symtab left, so the flush shim"
    echo "       cannot resolve compiler-rt's hidden __llvm_profile_write_file."
    echo "       Training would write no .profraw. Train bun-profile (unstripped),"
    echo "       not the stripped bun."
    exit 1
  fi

  echo "=== PGO training run ($PGO_ROUNDS rounds) ==="
  # Train under the TARGET CPU model, not the runner's CPU.
  #
  # The GitHub runner has SSE4.2/AVX2, so simdutf's runtime dispatch selects a
  # vector kernel during training. The scalar fallback implementation -- the
  # only one a Core 2 (or any pre-Nehalem x86-64) ever executes -- gets zero
  # profile counts, and clang's -fprofile-use then compiles it as cold code:
  # optimized for size, so its loops are NOT auto-vectorized. Measured on run
  # 51789893073's binary: fallback::utf8_length_from_utf16le was a plain
  # 21-instruction-per-code-unit scalar loop instead of the SSE2-vectorized
  # loop a normal -O3 build gets, and it took 62% of writeFileSync's user time
  # -> fileio +23.5% vs the non-PGO build.
  #
  # Running the training under `qemu -cpu $QEMU_CPU` (the same model as the
  # runtime gate) makes the profile describe the code the target CPU actually
  # dispatches to. The script does the same JS work either way, so the counts
  # are the same; only the CPU-dispatched kernels change.
  TRAIN_PREFIX=()
  TRAIN_DESC="native (host CPU)"
  if [ -n "$QEMU_BIN" ]; then
    TRAIN_PREFIX=("$QEMU_BIN" -cpu "$QEMU_CPU")
    TRAIN_DESC="qemu -cpu $QEMU_CPU"
    echo "training under ${TRAIN_PREFIX[*]} so the profile matches the target CPU"
  else
    echo "WARN: qemu not available; training on the host CPU -- CPU-dispatched scalar fallbacks may stay cold"
  fi
  echo "$TRAIN_DESC" > "$PGO_DIR/training.txt"

  # The instrumented binary is several times slower (and qemu adds emulation
  # overhead), so the script is short; a few rounds just make the counts less
  # noisy without costing meaningful time next to the two full builds.
  for round in $(seq 1 "$PGO_ROUNDS"); do
    echo "--- training round $round/$PGO_ROUNDS ($TRAIN_DESC) ---"
    LLVM_PROFILE_FILE="$PGO_DIR/%p-%m.profraw" \
      LD_PRELOAD=/tmp/pgo-flush.so \
      "${TRAIN_PREFIX[@]}" "$GEN" /work/ci/pgo-train.mjs
  done

  shopt -s nullglob
  RAW=("$PGO_DIR"/*.profraw)
  shopt -u nullglob
  echo "profile files: ${#RAW[@]}"
  if [ "${#RAW[@]}" -eq 0 ]; then
    echo "ERROR: training ran but wrote no .profraw into $PGO_DIR"
    ls -la "$PGO_DIR"
    echo "--- one more training run, verbose, to show what the shim saw ---"
    LLVM_PROFILE_FILE="$PGO_DIR/%p-%m.profraw" LD_PRELOAD=/tmp/pgo-flush.so \
      PGO_FLUSH_VERBOSE=1 "${TRAIN_PREFIX[@]}" "$GEN" -e '1' || true
    exit 1
  fi
  du -sh "$PGO_DIR"
  raw_bytes=0
  for f in "${RAW[@]}"; do raw_bytes=$((raw_bytes + $(stat -c%s "$f"))); done
  echo "raw profile bytes: $raw_bytes"

  echo "=== merge profiles ==="
  llvm-profdata merge -sparse "${RAW[@]}" -o "$PGO_DIR/merged.profdata"
  ls -lh "$PGO_DIR/merged.profdata"
  echo "--- merged profile summary ---"
  llvm-profdata show "$PGO_DIR/merged.profdata" | tee "$PGO_DIR/summary.txt" | head -6

  # Sparse profiles drop zero-count functions, so the presence of simdutf's
  # fallback kernel is proof that the profile was collected on the target CPU's
  # dispatch path. Trained on an AVX2/SSE4.2 host this function is absent and
  # gets compiled cold -- the fileio regression this gate exists to catch.
  echo "--- target-CPU dispatch coverage in profile ---"
  llvm-profdata show --all-functions "$PGO_DIR/merged.profdata" > "$PGO_DIR/functions.txt"
  if grep -q 'simdutf8fallback.*utf8_length_from_utf16le' "$PGO_DIR/functions.txt"; then
    grep 'simdutf8fallback.*utf8_length_from_utf16le' "$PGO_DIR/functions.txt" | tee "$PGO_DIR/fallback-coverage.txt"
  elif [ -n "$QEMU_BIN" ]; then
    echo "ERROR: the profile has no simdutf fallback::utf8_length_from_utf16le even though training ran under qemu"
    echo "       the target CPU would run an unprofiled, size-optimized scalar loop"
    exit 1
  else
    echo "WARN: the profile has no simdutf fallback kernel (training ran on the host CPU)"
  fi

  echo "=== PGO pass 2/2: profile-use build ==="
  build_bun \
    --profile=release-local \
    --lto="$LTO" \
    --debug-info=none \
    --build-dir=build/pgo-use \
    --pgo-use="$PGO_DIR/merged.profdata" \
    -j"$JOBS"
  BUILD_DIR=build/pgo-use

  # Evidence that the profile was consumed rather than silently ignored: the
  # runtime is gone, and the linker keeps the profile's .text.hot sections.
  echo "=== profile-use evidence ==="
  # Section check, not symbols: the shipped bun is stripped.
  USE_SECTIONS=$(readelf -SW "$BUILD_DIR/bun" 2>/dev/null | grep -c '__llvm_prf' || true)
  if [ "$USE_SECTIONS" -ne 0 ]; then
    echo "WARNING: pass-2 binary still carries $USE_SECTIONS __llvm_prf_* sections (instrumentation did not go away)"
  else
    echo "no instrumentation sections in pass-2 binary (expected)"
  fi
  echo -n ".text.hot sections in pass-2 binary: "; readelf -SW "$BUILD_DIR/bun" 2>/dev/null | grep -c '\.text\.hot' || true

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
# VERIFY: QEMU runtime gate (hard, fails the build)
# ─────────────────────────────────────────────────────────────────────────────
# The static scan that used to define BUN here is gone (ci/audit-isa.sh replaced
# it), but the gate below still runs the binary itself.
BUN="$BUILD_DIR/bun"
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
  echo "WARN: qemu not available; runtime gate skipped (the ISA audit still runs)"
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

# ─────────────────────────────────────────────────────────────────────────────
# ISA AUDIT: full sweep of every executable section (hard gate)
# ─────────────────────────────────────────────────────────────────────────────
# The sampled 8 MiB window this replaced could only ever be informational: ~90%
# of .text was never looked at. The full sweep costs 10-20 minutes and answers
# the question this repo exists for -- does anything outside the CPUID-dispatched
# Highway SIMD kernels need an instruction the target CPU does not have?
if [ "$AUDIT" = "on" ] && [ -x /work/ci/audit-baseline.sh ]; then
  echo "=== ISA audit (full sweep of every executable section) ==="
  if bash /work/ci/audit-baseline.sh dist/bun --summary /work/isa-audit.txt; then
    echo "ISA AUDIT PASSED"
  else
    echo "ERROR: ISA audit failed -- this binary would #UD on the target CPU"
    cat /work/isa-audit.txt 2>/dev/null || true
    exit 1
  fi
elif [ "$AUDIT" = "off" ]; then
  echo "WARN: ISA audit skipped (AUDIT=off)"
else
  echo "WARN: ci/audit-baseline.sh is missing; ISA audit skipped"
fi

if [ "$CCACHE" = "on" ]; then
  echo "=== ccache stats ==="
  ccache --show-stats | head -25 || true
fi

echo "=== ALL DONE ==="
