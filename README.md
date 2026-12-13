# bun-baseline-build

在 GitHub Actions 上从源码编译 **x86-64 baseline（x86-64-v1）** 的 [Bun](https://bun.sh)，使它在缺少 SSE4.2 / POPCNT / AVX 的早期 64 位 CPU（如 **Intel Celeron E3200 / Penryn**，2008）上 **原生运行**，不再需要 `qemu-x86_64` 模拟。

> 目标：把原本只能跑在 Nehalem（2008 年末）及更新 CPU 上的 Bun，降到能在 Penryn 这一代 Core 2 上直接执行。

---

## 背景

Bun 官方所有 x64 构建（包括标称的 “baseline”）都以 **Nehalem** 为指令集下限，编译标志为 `-march=nehalem`。Nehalem 要求 **SSE4.2 / POPCNT**，而更早的 **Penryn** 只有 SSE4.1，没有 SSE4.2、也没有 AVX。于是官方二进制在 Penryn 上一启动就 `SIGILL`（非法指令）。

x86-64 微架构等级大致为：

| 等级 | 代表 CPU | 关键要求 |
|------|----------|----------|
| **v1 (baseline)** | 任意 x86-64 | SSE2 |
| **v2** | Nehalem 起 | SSE4.2 + POPCNT |
| **v3** | Haswell 起 | AVX2 |
| **v4** | Skylake-SP 起 | AVX-512 |

本项目产出的是 **v1** 级别、无 SSE4.2、无 AVX 的 Bun。

---

## 原理 / 构建管线

1. **降级编译标志**
   构建前把 `scripts/build/flags.ts` 里的 `-march=nehalem` 全量替换为 `-march=x86-64`。
   经 Bun 内部的 `computeCpuTargetFlags()`，该标志同时作用于：
   - clang（C / C++ 编译）
   - rustc（自动映射为 `-Ctarget-cpu=x86-64`）

2. **WebKit / JSC 从源码编译**
   Bun 的 JS 引擎 JSC 来自 WebKit。官方预编译的 WebKit 同样是 nehalem 构建，无法使用。
   因此必须走 **local 源码模式**：
   - `--profile=release-local`
   - 环境变量 `BUN_WEBKIT_PATH` 指向按 Bun 锁定 SHA（`scripts/build/deps/webkit.ts` 中的 `WEBKIT_VERSION`）克隆的 `oven-sh/WebKit`
   - 让 JSC / WTF / bmalloc 也按 `-march=x86-64` 一起编译

3. **为什么用 Arch Linux 容器（而非 Ubuntu）**
   这是本项目的关键经验：
   - Bun 静态链接 C++ 运行时（libstdc++）。**Ubuntu 26.04 的静态 libstdc++ 是 x86-64-v3**（约 3.4 万条 AVX），链接进去后在 Penryn 上一启动就 SIGILL。
   - **Ubuntu 24.04 的 gcc-14 libstdc++ 缺少 C++23 的 `std::ranges::contains`**（该特性需 GCC 15+），WebKit 编译直接报错。
   - **Arch 全仓库默认按 x86-64-v1 编译**，其静态 libstdc++ 零 AVX；同时 GCC 16 完整支持 C++23。两者兼得，故选用 `archlinux:latest` 容器。

4. **预检（Preflight）**
   在正式编译前先做一次小体检，快速失败以免浪费数小时：
   - 用 `std::ranges::contains` 验证 C++23 可用（注意：该符号在 `<algorithm>`，不在 `<ranges>`）
   - 编译一个 `-static-libstdc++` 小程序，用 `objdump` 断言 **AVX 指令数 = 0**

5. **产物校验**
   - 静态扫描 SSE4.2 / AVX 助记符数量（信息性）
   - 最终以 **真机原生运行** 为准（见下）

---

## 运行方式

- 推送到 `main` 分支，或在 Actions 页面手动 **Run workflow**（`workflow_dispatch`）触发。
- 全程约 **2–4 小时**，WebKit 源码编译是耗时大头。已关闭 LTO（`--lto=off`）并设 `--debug-info=none` 以降低耗时与内存峰值。
- 构建在 `archlinux:latest` 容器内进行；宿主用 `jlumbroso/free-disk-space` 回收磁盘，并额外挂 24G swap 抵御 WebKit 链接阶段的内存尖峰。

### 输入 / 依赖（容器内）

通过 `pacman` 安装：`base-devel cmake git go libiconv libtool make pkgconf python rustup sed unzip ruby ruby-erb ruby-rake llvm clang lld ccache nodejs npm binutils icu sqlite bison flex gperf perl ninja which diffutils curl wget xz`。

关键版本约束：

- **LLVM 23.1.1**（Bun 构建系统强制 `>=23.1.0 <23.1.99`；Arch 现为 23.1.7，落在区间内）
- **Rust**：由 `rust-toolchain.toml` 指定的 nightly，`rustup` 会自动安装
- **Ruby**：WebKit 代码生成需要 `erb`；Arch 把 `erb`/`rake` 拆成独立包 `ruby-erb`、`ruby-rake`，必须显式安装

---

## 产物

- GitHub Actions 上传 artifact：**`bun-x86-64-baseline`**
- 二进制路径：`bun/build/release-local/bun`（约 141 MB，`ELF 64-bit LSB executable, x86-64`）
- 实测版本：**Bun 1.5.0**

---

## 验证与使用

**重要：以真机原生运行作为最终判据。**

静态扫描会看到二进制里有数万条 AVX / 部分 SSE4.2 指令，但这些主要来自 [Highway](https://github.com/google/highway) SIMD 库的**运行时 CPUID 分发**分支——在 Penryn 上根本不会被选中执行，属于安全死代码。因此：

- ✅ **正确的验证**：把二进制拿到目标 Penryn 机器上直接 `./bun --version` 并跑一段 JS（字符串/UTF-8/JSON/加密等）确认。
- ⚠️ **不要**用 `qemu-x86_64 -cpu Penryn -L /` 做判据：`-L /` 会套用宿主（如 Ubuntu runner）的 glibc，与在 Arch 容器内链接的二进制 ABI 不匹配，会**假阴性**失败。

本机实测对比（同一份 500 万次循环工作量）：

| 指标 | 原生 bun | qemu 模拟 | 提升 |
|------|----------|-----------|------|
| 启动 `--version` | 0.08s | 0.82s | ~10× |
| 完成同样计算 | 260ms | 3659ms | ~14× |
| 消耗 CPU 时间 | 102ms | 2216ms | 省 ~22× |

### 部署（以 magpie 为例）

1. 下载 artifact 并放到稳定路径，例如 `~/.local/share/magpie-native/bun`。
2. 新建轻量包装 `~/.local/bin/magpie-bun`（设置 `BUN_INSTALL_CACHE_DIR` 后 `exec` 原生 bun）。
3. 将 `MAGPIE_BUN` 指向该包装：`~/.config/environment.d/90-magpie-bun.conf` 内写 `MAGPIE_BUN=/home/<user>/.local/bin/magpie-bun`（下次登录生效）。
4. 旧 qemu 包装保留作回退。

---

## 常见问题 / 踩坑记录

- **`error: no member named 'contains' in namespace 'std::ranges'`**
  C++23 特性需 GCC 15+ 的 libstdc++；且 `std::ranges::contains` 定义在 `<algorithm>`。Ubuntu 24.04 的 gcc-14 不满足。

- **`error[E0080]: evaluation panicked: failed to slice string ... env::GIT_SHA_SHORT`**
  容器以 root 运行、而工作区文件属 runner 用户，git 报 “dubious ownership” 拒绝读取，`getGitRevision()` 回退成 `"unknown"`（7 字符），Rust 侧 `SHA.split_at(9)` 越界 panic。修复：`git config --global --add safe.directory '*'`。

- **`cannot load such file -- erb (LoadError)`**
  Arch 将 `erb` 从 ruby 核心拆出。修复：安装 `ruby-erb`（及 `ruby-rake`）。

- **qemu `-cpu Penryn` 冒烟测试失败**
  多为 glibc/ABI 不匹配导致的假阴性，不代表二进制有问题；以真机原生运行为准。

- **内存不足 / 超时**
  WebKit 编译吃内存。workflow 已加 24G swap + `-j2` + 关闭 LTO；若仍失败，改用 larger runner 或 self-hosted。

---

## 仓库结构

```
.
├── .github/workflows/build-bun-baseline.yml   # CI：宿主准备 + 容器内构建 + 上传 artifact
├── ci/build-arch.sh                            # 容器内脚本：装依赖 + 预检 + 编译 Bun
└── README.md
```

---

## 致谢与说明

- 构建流程基于 [oven-sh/bun](https://github.com/oven-sh/bun) 官方 `scripts/build.ts` 与 `scripts/build/*`。
- WebKit 来自 [oven-sh/WebKit](https://github.com/oven-sh/WebKit)。
- 本仓库仅包含构建脚本，不含任何二进制产物或凭据。脚本按现状提供，供在老旧 x86-64 硬件上构建 Bun 参考使用。
