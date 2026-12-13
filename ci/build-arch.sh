#!/usr/bin/env bash
# Build bun for x86-64 baseline (Penryn) inside an Arch Linux container.
# Arch targets x86-64 (v1) for all packages, so the statically-linked libstdc++
# is AVX-free -- unlike Ubuntu 24.04/26.04 whose static libstdc++ is x86-64-v3.
set -euxo pipefail

echo "=== environment ==="
cat /etc/os-release
uname -m

echo "=== pacman full sync + deps (Arch is rolling: partial upgrade breaks) ==="
pacman -Syu --noconfirm
pacman -S --noconfirm --needed \
  base-devel cmake git go libiconv libtool make pkgconf python rustup sed unzip ruby ruby-erb ruby-rake \
  llvm clang lld ccache nodejs npm binutils icu sqlite bison flex gperf perl ninja \
  which diffutils curl wget xz

echo "=== toolchain versions ==="
clang++ --version | head -1
gcc --version | head -1
go version
node --version

echo "=== rustup init (bun's rust-toolchain.toml installs the pinned nightly itself) ==="
rustup default stable
rustup show

echo "=== bootstrap bun (runs on the modern CI host CPU, not the Penryn target) ==="
curl -fsSL https://bun.com/install | bash
export PATH="$HOME/.bun/bin:$PATH"
bun --version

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

echo "=== BUILD bun (release-local = baseline JSC from source, no LTO) ==="
# The container runs as root over runner-owned files; without this git refuses to
# read /work/bun ("dubious ownership"), getGitRevision() falls back to "unknown"
# (7 chars) and Rust panics on SHA.split_at(9).
git config --global --add safe.directory '*'
cd /work/bun
git rev-parse HEAD
export BUN_WEBKIT_PATH=/work/WebKit
free -h || true
df -h / || true
bun scripts/build.ts --profile=release-local --lto=off --debug-info=none --build-dir=build/release-local -j2

echo "=== BUILD DONE ==="
ls -la build/release-local/bun
file build/release-local/bun || true
