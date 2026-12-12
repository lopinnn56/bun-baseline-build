# bun-baseline-build

在 GitHub Actions 上从源码编译 **x86-64 baseline（x86-64-v1）** 的 Bun，使它在缺少 SSE4.2 / POPCNT / AVX 的老 CPU（如 Intel Celeron E3200 / Penryn）上 **原生运行**，不再需要 qemu-x86_64 模拟。

## 原理
- Bun 官方所有 x64 构建的基线是 Nehalem（`-march=nehalem`，要求 SSE4.2），Penryn 跑不了 → SIGILL。
- 本仓库在构建前把 `scripts/build/flags.ts` 里的 `-march=nehalem` 改成 `-march=x86-64`。经 `computeCpuTargetFlags`，该标志同时作用于 clang(C/C++) 与 rustc(`-Ctarget-cpu=x86-64`)。
- Bun 的 JS 引擎 JSC 来自 WebKit。官方预编译 WebKit 也是 nehalem 构建。因此必须用 **local 源码模式**（`--profile=release-local` + `BUN_WEBKIT_PATH` 指向 oven-sh/WebKit 克隆），让 JSC/WTF/bmalloc 也按 `-march=x86-64` 一起编译。
- 产物用 `qemu-x86_64 -cpu Penryn` 冒烟测试：能打印版本并运行 JS，即说明没有非法的 SSE4.2 指令。

## 运行
- 推送到 `main` 或手动 `workflow_dispatch` 即触发。
- 全程约 2–4 小时（WebKit 源码编译是大头），已关 LTO(`--lto=off`) 降低耗时/内存。

## 资源要求 / 已知风险
- 需要 **LLVM 23.1.1（精确版本）**。`apt.llvm.org` 的 23.x 若与 23.1.1 不符，构建会拒绝；届时装对应版本或设 `LLVM_CONFIG`。
- WebKit 源码编译非常吃 **磁盘 / 内存 / 时间**。`ubuntu-latest` 已加 free-disk-space 回收空间；若因磁盘或超时失败，改用 **larger runner 或 self-hosted**。
- JSC 可能存在未加 CPUID 门控的 SSE4.2 用法；即便按 baseline 编译，仍需靠最后的 qemu Penryn 冒烟测试确认。若报 SIGILL，需针对报错符号加 `-march` 门控或打补丁。

## 拿到产物后
1. 下载 artifact `bun-x86-64-baseline`。
2. 替换本机 `~/.local/share/magpie-qemu/bun`。
3. 删掉 `MAGPIE_BUN` 包装（`~/.local/bin/magpie-bun-qemu` 与 `~/.config/environment.d/90-magpie-bun.conf` 里的设置），magpie 即改用原生 bun。
