# bun-baseline-build

在 GitHub Actions 上从源码编译 **x86-64 baseline / Core 2（Penryn 级）** 的 [Bun](https://bun.sh)，使它在缺少 SSE4.1 / SSE4.2 / POPCNT / AVX 的早期 64 位 CPU（如 **Intel Celeron E3200 / Wolfdale**，2008）上 **原生运行**，不再需要 `qemu-x86_64` 模拟。

> 目标：把原本只能跑在 Nehalem（2008 年末）及更新 CPU 上的 Bun，降到能在 Penryn/Core 2 这一代直接执行。

---

## 背景与一处重要更正

Bun 官方所有 x64 构建（包括标称的 “baseline”）都以 **Nehalem** 为指令集下限，编译标志为 `-march=nehalem`。Nehalem 要求 **SSE4.2 / POPCNT**；更早的 Core 2 没有 SSE4.2，也没有 AVX。于是官方二进制在 Core 2 上一启动就 `SIGILL`（非法指令）。

x86-64 微架构等级大致为：

| 等级 | 代表 CPU | 关键要求 |
|------|----------|----------|
| **v1 (baseline)** | 任意 x86-64 | SSE2 |
| **v2** | Nehalem 起 | SSE4.2 + POPCNT |
| **v3** | Haswell 起 | AVX2 |
| **v4** | Skylake-SP 起 | AVX-512 |

**更正（本文档早期版本写错了）**：曾写成「Penryn 有 SSE4.1、只缺 SSE4.2」。实际是——Penryn **核心**支持 SSE4.1，但 Intel 在 **Celeron / Pentium 品牌**的 Wolfdale 型号上把 SSE4.1 关掉了。本机实测：

```
$ grep -m1 '^flags' /proc/cpuinfo | tr ' ' '\n' | grep -E '^(sse.*|ssse3|avx.*|popcnt)$'
sse
sse2
ssse3          # ← 只有 SSSE3，没有 sse4_1、没有 sse4_2、没有 popcnt、没有 avx
```

按指令集说，可选的目标不是「v1（纯 SSE2）」，而是 **SSSE3**，即 `-march=core2`：

- `core2` 给到 SSSE3（`pshufb` / `palignr` / `pmaddubsw` / `pabs*` / `phadd*`），比 SSE2 多一批字节洗牌与点积指令；
- 整个 Core 2 家族（Merom/Conroe/Wolfdale/Penryn）都支持 SSSE3，覆盖面不变；
- 仍然不含 SSE4.1/SSE4.2/AVX，所以 Celeron E3200 能跑。

但**实测不支持这个方向**：在同一份 bun 提交上只改 `-march`，`core2` 反而更慢
（最好成绩总耗时 +8.6%，`hash` +88%、`json` +79%、`sha256` +46%、`base64` +35%）。
所以默认仍是 **`x86-64`**，`core2` 仅作为可选项保留。详见下面「实测」一节。

---

## 原理 / 构建管线

1. **降级编译标志**
   构建前把 `scripts/build/flags.ts` 里的 `-march=nehalem` 全量替换为 `-march=$MARCH`（默认 `x86-64`）。
   经 Bun 内部的 `computeCpuTargetFlags()`，该标志同时作用于：
   - clang（C / C++ 编译）
   - rustc（自动映射为 `-Ctarget-cpu=<arch>`）

   额外补两件事：
   - 清掉仓库里残留的 `-msse4.2` / `-mpopcnt`
   - 顺手把克隆下来的 WebKit 树里的 `-march=nehalem` 也替换掉。WebKit 的 `.github/scripts/lanes.mjs` 硬编码了 9 处 `NEHALEM`（预编译 lane 用）；虽然本地源码构建走的是 bun 自己的 CMake 路径，但留着是个隐患。

2. **WebKit / JSC 从源码编译**
   官方预编译的 WebKit 同样是 nehalem 构建，无法使用，必须走 **local 源码模式**：
   - `--profile=release-local`
   - `BUN_WEBKIT_PATH` 指向按 Bun 锁定 SHA（`scripts/build/deps/webkit.ts` 的 `WEBKIT_VERSION`）克隆的 `oven-sh/WebKit`
   - 让 JSC / WTF / bmalloc 也按 `-march=$MARCH` 一起编译

3. **为什么用 Arch Linux 容器（而非 Ubuntu）**
   - Bun 静态链接 libstdc++。**Ubuntu 26.04 的静态 libstdc++ 是 x86-64-v3**（约 3.4 万条 AVX），链进去启动即 SIGILL。
   - **Ubuntu 24.04 的 gcc-14 libstdc++ 缺 C++23 的 `std::ranges::contains`**（需 GCC 15+），WebKit 编译直接报错。
   - **Arch 全仓库默认按 x86-64-v1 编译**，静态 libstdc++ 零 AVX；同时 GCC 16 完整支持 C++23。两者兼得。

4. **预检（Preflight）**
   正式编译前先做小体检，快速失败以免浪费数小时：
   - 用 `std::ranges::contains` 验证 C++23 可用（注意：符号在 `<algorithm>`，不在 `<ranges>`）
   - 编译 `-static-libstdc++` 小程序，用 `objdump` 断言 **AVX 指令数 = 0**
   - 断言 `flags.ts` 里确实出现了本次的 `-march=$MARCH`（防止 patch 步骤静默失效）

5. **门禁（两道，硬性，失败即断构建）**

   **第一道：全量指令集审计**（`ci/audit-isa.sh` + `ci/audit-baseline.sh`）。
   以前只扫 `.text` 前 8 MB 并打印计数（信息性、不拦），等于漏掉 ~90% 的代码。
   现在对**每个可执行段**做全量线性扫描（141 MB 的 bun 约 3079 万条指令），命中就带地址打出来。
   产物里**确实存在**在 E3200 上会 `#UD` 的指令——实测非 PGO 产物 97,111 条、
   PGO 产物 84,913 条（AVX2 占约 79%、AVX-512 约 18%，其余是 SSE4.1+/AES/popcnt）。
   它们**不是散落的**：全部集中在 25（非 PGO）/ 35（PGO）个连续簇里，来自
   `src/jsc/bindings/highway_*.cpp` 的多目标 SIMD 内核，运行期由 `hwy::SupportedTargets()`
   按 CPUID 选择，Core 2 上根本不会跳进去。

   所以门禁的判据是「**除了这些 CPUID 分发块，别的地方不许有**」，四条界全部来自实测：

   | 界 | 阈值 | 实测：非 PGO / PGO |
   |---|---|---|
   | 簇数 | ≤48 | 25 / 35 |
   | 单簇大小 | ≤1 MiB | 623 KiB / 567 KiB |
   | 致命指令总数 | ≤150,000 | 97,111 / 84,913 |
   | 「小簇」数（<20 条命中） | ≤10 | 3 / 5 |

   最后一条是真正的探针：真的 SIMD 内核是成百上千条向量指令的块，而**漏进普通函数**的
   SSE4.2/AVX 会变成「每个函数一个簇、一个簇只有一两条命中」，小簇数量立刻上去。

   > 为什么不用「`.text` 前 N MiB 必须干净」这种更直觉的判据：**PGO 构建会重排布局**。
   > 实测 PGO 产物在 `.text+0x85799` 有 900 字节、109 条 AVX-512/AVX2 指令的连续块
   > （一个 Highway 内核，被 profile 判成冷代码挪到了 `.text` 前段），固定窗口会把它误判成泄漏。

   **第二道：运行时门禁**。在同一个 Arch 容器内用 qemu 模拟目标 CPU 执行 `--version`
   和一段 JS 冒烟测试（UTF-8 / 正则 / JSON / hash / SHA-256 / base64）。**跑通才算通过。**

   > ⚠ CPU 模型必须是 `core2duo`（等价 `Conroe-v1`），**不要用 `Penryn`**：qemu 的 `Penryn` 模型包含 SSE4.1，比真实的 Celeron E3200 宽松，会放过「偷偷用了 SSE4.1」的构建。实测 `core2duo` 对 `pcmpeqq`(SSE4.1) 和 `popcnt`(SSE4.2) 都会 SIGILL，`Penryn` 则放行 `pcmpeqq`。

   > ⚠ 也不要在**宿主机**上跑 `qemu-x86_64 -L /`：那会套用宿主的 glibc，与在 Arch 容器内链接的 ABI 不匹配，产生假阴性。

6. **产物**
   `strip --strip-all` → `dist/bun`，并生成 `dist/SHA256SUMS`。

---

## 性能与构建时间优化

相比最初版本，这一版做了这些改动（按收益排序）：

| # | 改动 | 为什么 | 预期效果 |
|---|------|--------|----------|
| 1 | `-march` 可配，默认保持 **`x86-64`** | 目标 CPU 有 SSSE3，但实测 `core2` 更慢（见实测节） | 默认值 = 快的那个；想验证可以手动跑 `core2` 对比 |
| 2 | **ccache 真正接上**（masquerade + 持久化） | 原脚本装了 ccache 却从没被调用，容器 `--rm` 后缓存也没了 | 重复构建命中率高时，WebKit 编译可从数小时降到十几分钟量级（取决于改动量） |
| 3 | **WebKit 检出缓存**（按 pinned SHA） | 每次跑都 `git fetch` 一个超大仓库 | 省数分钟 |
| 4 | `-j2` → **`-j$(nproc)`** | 原脚本只用了一半核心 | 4 核 runner 上墙钟时间明显下降（配合 24G swap 抗内存尖峰） |
| 5 | **pacman 包缓存挂载** | 每次都重下数百 MB 包 | 省 2–3 分钟 |
| 6 | **qemu 运行时硬门禁** | 原为 `continue-on-error: true` 的信息性检查 | 坏构建在 CI 内就红，不必下载回真机才发现 |
| 7 | WebKit `lanes.mjs` 的 nehalem 一并中和 | 避免残留隐患 | 正确性兜底 |
| 8 | `strip` + `SHA256SUMS` + `dist/` | 部署要校验 | 产物干净、可验签 |
| 9 | 固定 `ubuntu-24.04` | `ubuntu-latest` 会漂移 | 可复现 |
| 10 | 参数化 `march/lto/pgo/jobs/use_cache` | 一个工作流覆盖多场景 | 不用改文件 |
| 11 | **PGO**（`--pgo-generate` / `--pgo-use`） | LLVM 按真实负载优化热点 | **实测合计 CPU −9.7%**（http −30%、regex −17%、json −13%、jit −5%、fileio −2.9%），全部 phase 不回退；**训练在 `qemu -cpu core2duo` 下跑**，否则目标 CPU 的标量 fallback 会被当成冷代码（见「PGO」与「实测：PGO」）。代价是两轮构建。需要 `ci/pgo-flush.c`（bun 用 `quick_exit` 退出） |
| 12 | **可复现基准**（`ci/bench.mjs`、`ci/bench-ab.mjs`） | 之前的性能数字是手敲的，别人无法复现，也无法判断改动有没有用 | 固定负载 + 交叉 A/B + **CPU 时间**（墙钟在负载 5–6 的 2 核桌面机上能自己骗自己 ±13%） |

关于**体积**：非 PGO 产物约 141 MB（`.text` 约 117.6 MB）；PGO 产物（qemu 训练）约 155 MB，
多出来的部分是目标 CPU 真正执行的 fallback 路径从「冷代码按体积优化」变成「热代码按速度优化」
（自动向量化/展开）的结果，换来的是下面实测的 −9.7% CPU。有一个**流传下来的错误说法**要纠正：
早期文档写「产物 `not stripped`，`.symtab`+`.strtab` 只有 56 KB，strip 省不了多少」——
那 56 KB 其实只是 `.dynsym`（1263 个动态符号）。bun 的构建本来就是链接 `bun-profile`
再 strip 一份成 `bun`（`scripts/build/bun.ts`），所以产物已经是 strip 过的，
`strip` 再怎么折腾也没有收益。这也是 PGO 必须拿 `bun-profile` 去训练的原因（见上文 PGO 一节）。
目标 CPU 的 L1i 只有 32 KB、L2 只有 1 MB，141 MB 的代码基本全冷——这正是 PGO/LTO
（布局与跨 TU 内联）值得做的依据。体积主要来自 **关闭了 LTO**（跨 TU 死代码消除没了）。想要更小更快，把 `lto` 设为 `on`——代价是链接阶段耗时和内存大幅上升，4 核/16 GB runner 上很可能撞 350 分钟上限，建议配 larger runner。

---

## 用法

### 触发

- 推送到 `main`，或在 Actions 页面 **Run workflow**。
- 手动触发时可调参数：

| 参数 | 默认 | 说明 |
|------|------|------|
| `march` | `x86-64` | `x86-64` = 只有 SSE2，实测**比 `core2` 快**；`core2` = 额外启用 SSSE3（实测更慢） |
| `bun_ref` | 空 = 钉住的快版本 `53b49df8318150f1acc5bbdbe88488d151d937f0` | **钉住 bun 的 commit / tag / 分支，短 SHA 也行（会自动展开）。这是目前最大的性能杠杆**，见下节实测。想跟随上游就显式填 `main` |
| `pgo` | `off` | `on` = **两轮构建**（插桩 → 在 `qemu -cpu core2duo` 下跑训练 → 按 profile 重建）。实测合计 CPU **−9.7%**（http −30%、regex −17%、json −13%、fileio −2.9%），代价是构建时间翻倍（55 → 100 分钟）。**要最快的产物就开它**，见「实测：PGO」 |
| `lto` | `off` | `on` = ThinLTO。实测构建 55 → 62 分钟（远没撞 350 分钟上限），但**性能是噪声级差异（−2.2% CPU）**、体积 +2.3%，所以默认关掉；见「实测：ThinLTO」 |
| `jobs` | 空 = `nproc` | 并行编译数；内存吃紧时调到 2 |
| `use_cache` | `true` | 复用 ccache / WebKit / bootstrap-bun 缓存 |

### PGO：按真实负载优化

`pgo=on` 时流水线做三步：

1. **插桩构建**：`--pgo-generate=/work/pgo`，clang 侧是 `-fprofile-generate`，rustc 侧是 `-Cprofile-generate`，
   所以 bun、JSC 和 Rust 那一半都会被插桩。
2. **训练**：用插桩二进制在 **`qemu -cpu core2duo`** 下跑 `ci/pgo-train.mjs`（和运行时门禁同一个 CPU 模型）。
   这个脚本刻意覆盖网关的真实负载——JSON 编解码、UTF-8 与正则、SHA-256/base64、JIT 密集的数值循环、
   文件 IO、一次本地 HTTP 往返。跑完会留下 `.profraw`，用 `llvm-profdata merge` 合成 `merged.profdata`。
3. **重建**：`--pgo-use=/work/pgo/merged.profdata`，编译器据此调整分支布局、内联与热路径。

**代价与注意：**

- 构建时间大约翻倍（两轮完整编译），插桩版二进制本身也慢几倍——训练脚本因此做得很短。
- 训练负载决定了优化方向：**练什么就优化什么**。要服务于网关，就保持脚本贴近网关的真实请求；
  如果你的用法完全不同，改 `ci/pgo-train.mjs` 再跑。
- 产物名会变成 `bun-<march>-pgo-baseline`（带 LTO 时是 `bun-<march>-lto-pgo-baseline`），方便区分。
- **这就是推荐产物**：`pgo=on` + `lto=off` + 钉住 `bun_ref`。实测数字见「实测：PGO」。
- PGO 不改变指令集要求，仍然受 `march` 约束，`qemu -cpu core2duo` 门禁照跑。
- 训练跑 3 轮（`PGO_ROUNDS` 可调），只是让计数不那么抖。在 qemu 下每轮 guest 时间约 1.1 s
  （CI 墙钟约 2 s），相对于两轮完整编译可以忽略。

#### 为什么训练必须跑在目标 CPU 模型下

GitHub runner 是带 SSE4.2/AVX2 的现代 CPU，而目标机 Celeron E3200 只有 SSSE3。
bun 里的 simdutf 会按 CPUID 在运行时选实现：runner 上训练选中的是 AVX2 内核，
E3200 上真正执行的是 `simdutf::fallback::implementation`（标量实现）。

`-fprofile-use` 会把 profile 里计数为 0 的函数当作冷代码、按体积优化：循环不再自动向量化，
并被挪进 `.text.unlikely`。于是 run 51789893073 的 PGO 产物里，
`fallback::utf8_length_from_utf16le` 从普通 `-O3` 的 SSE2 自动向量化循环退化成了逐 code unit 的
标量循环（PC 采样：占 `writeFileSync` 用户态时间的 62%），`writeFileSync` / `Buffer.from` /
`Blob` 的 UTF-16→UTF-8 路径慢 40–67%，`fileio` 相位 +19.9%（首版 +25.7%）。
`TextEncoder` 走另一个长度内核（`utf8_length_from_utf16le_with_replacement`），没有退化，
所以当时看起来「只有 fs 慢」——加厚训练脚本里的 file IO 也没用，因为 profile 本身没有问题，
问题是它把哪个实现练热了。

修复：训练改在 `qemu -cpu core2duo` 下跑。插桩二进制在 qemu 里做的 JS 工作完全一样
（训练脚本输出 `sink=3520491` 不变），但 simdutf 的分发会落到 fallback，
profile 就会覆盖目标 CPU 真正执行的标量内核。构建脚本还会断言合并后的稀疏 profile 里存在
`_ZNK7simdutf8fallback14implementation24utf8_length_from_utf16leEPKDsm`
（稀疏 profile 只保留计数非 0 的函数；在 AVX2 runner 上训练时它必然缺席），没有就直接失败。
同一份 profile 里还包含 `utf8_length_from_utf16le_with_replacement`，两个内核都按热代码优化。

#### 一个必须知道的坑：bun 用 `quick_exit()` 退出，`atexit` 永远不跑

第一次把 PGO 接上（run 50561319173）时，插桩构建成功、训练脚本也跑完了，
但 `/work/pgo` 里 **0 个 `.profraw`**，`llvm-profdata merge` 直接报错，整轮 54 分钟后红掉。

根因不在构建参数：clang 的 `-fprofile-generate` 让 compiler-rt 的 profile runtime
**在 `atexit` 钩子里**写 `.profraw`；而 bun 结束进程走的是 `quick_exit()`
（bun 自己的链接参数里就有 `-Wl,--wrap=quick_exit`，见 `scripts/build/flags.ts` 和
`src/jsc/bindings/workaround-missing-symbols.cpp`），`quick_exit` 只走 `at_quick_exit` 列表，
`atexit` 钩子永远没有机会执行。在本机用原版 bun 1.5.0 直接复现：

```
$ LD_PRELOAD=atexit_probe.so bun --version
ctor ran            <- 预加载库的构造函数跑了
                    <- 它注册的 atexit 处理函数没跑
$ LD_PRELOAD=exit_probe.so bun -e '1'    -> quick_exit
```

所以**没有任何编译开关能修好它**：profile 必须在进程被 `quick_exit` 拆掉之前，
从进程内部主动刷出去。`ci/pgo-flush.c` 就是干这个的：

- 以 `LD_PRELOAD` 注入，拦截 `quick_exit()` / `_exit()`；
- 转发给 libc 之前，先调 compiler-rt 的 `__llvm_profile_write_file()`；
- 该符号在 `libclang_rt.profile` 里是 `GLOBAL HIDDEN`，`dlsym()` 看不到，所以 shim
  直接读自己的可执行文件（训练用的是未 strip 的二进制）的 `.symtab` 找到地址，
  再用 `/proc/self/maps` 里的加载基址换算；
- 顺带覆盖 bun 自己那层 `__wrap_quick_exit → dlsym(RTLD_NEXT, "quick_exit")` 的间接调用
  （已用同样的 `-Wl,--wrap=quick_exit` 写法在本地验证过）。

训练之后 `ci/build-arch.sh` 会核对：`.profraw` 数量、合并后的 profile 摘要，
以及第二轮二进制里 `__llvm_profile_write_file` 已经消失、`.text.hot` 段确实出现——
**没有这些证据就不算 PGO 生效**。

### 基准：可复现的测量

以前这里的性能数字是手敲命令跑出来的，既不能复现也没法判断某次改动到底有没有用。
现在仓库里有同一份负载：

```bash
# 在目标机器上跑（绑核，减少调度抖动）
taskset -c 0 ./bun ci/bench.mjs                      # 5 轮，打印表
taskset -c 0 ./bun ci/bench.mjs --rounds=9 --json    # 机器可读
```

负载覆盖网关会踩到的路径：冷启动、JSON 编解码、UTF-8 编解码、正则、SHA-256、base64、
`Bun.hash`、排序、JIT 密集数值循环、文件读写、本地 HTTP 往返（`Bun.serve` + `fetch`）。
每个 phase 都刻意做小（几毫秒到几百毫秒），整轮几秒钟，方便反复跑。

两个二进制对比用交叉跑，别用「先跑 A 再跑 B」——这台 Celeron 只有两个核、没有散热余量，
谁后跑谁吃亏：

```bash
taskset -c 0 bun ci/bench-ab.mjs --a=./bun-baseline --b=./bun-pgo --runs=3 --rounds=9
```

它会交替调用两个二进制，把所有样本汇总后给出 median 和 min 两列的差异。
**在这台机器上看 min 列**：median 会被桌面上别的东西（浏览器 WebKitWebProcess、编辑器、
agent 自己）污染，min 不会。一个 phase 的 median 与 min 相差很大，说明这轮测的时候机器很忙。

### 实测：PGO（同一提交、同一 `-march`、同一 WebKit，只有 PGO 开关不同）

三次 PGO 构建都钉住 bun `53b49df83`、`-march=x86-64`、`lto=off`，只有训练方式不同。
本机 Celeron E3200、`taskset -c 0`、`ci/bench-ab.mjs --runs=8 --rounds=16`（每 phase 128 个样本，CPU 时间）：

| 状态 | run | 训练方式 | 合计 CPU（vs 非 PGO） | fileio（vs 非 PGO） |
|---|---|---|---|---|
| 补训练前（首版 PGO） | [50579563903](https://github.com/lopinnn56/bun-baseline-build/actions/runs/50579563903) | runner CPU，fileio 训练很薄 | 284 → 257 ms（**−9.5%**） | 22.5 → 28.3 ms（**+25.7%**） |
| 补训练后（加厚 fileio 训练） | [51789893073](https://github.com/lopinnn56/bun-baseline-build/actions/runs/51789893073) | runner CPU，加厚 fileio 训练 | 275 → 255 ms（**−7.1%**） | 23.1 → 27.6 ms（**+19.9%**） |
| 修好后（训练改到 qemu） | [51811267651](https://github.com/lopinnn56/bun-baseline-build/actions/runs/51811267651) | `qemu -cpu core2duo` | 272 → 246 ms（**−9.7%**） | 23.1 → 22.4 ms（**−2.9%**） |

中间那一版说明了为什么「加厚 fileio 训练」没用：fileio 的回归不是训练量不够，
而是训练跑在 AVX2 runner 上，目标 CPU 的 fallback 内核被当成冷代码（见上节）。
第三版把训练改到 `qemu -cpu core2duo` 后，fileio 从 +19.9% 变成 −2.9%。

run 51811267651：训练产出 3 份 `.profraw`（共 167.5 MB），合并成 3.7 MB `merged.profdata`，
其中 **11,170 个函数**带计数；稀疏 profile 里包含
`simdutf::fallback::implementation::utf8_length_from_utf16le` 与 `..._with_replacement`
（构建脚本的硬门禁）。第二轮二进制里 `__llvm_prf_*` 段全部消失、`.text.hot` 出现，
运行时门禁（`qemu -cpu core2duo`）与全量 ISA 审计（26 个 cluster、97,744 条 fatal、3 个小簇，
四条界内）全部 PASS。

同一轮 `--runs=8 --rounds=16` 的分相位结果（run 51811267651）：

| phase | 基线 CPU | 新 PGO CPU | 变化 |
|---|---|---|---|
| http | 25.1 ms | 17.5 ms | **−30.0%** |
| regex | 10.8 | 9.02 | **−16.6%** |
| json | 22.2 | 19.3 | **−13.1%** |
| hash | 23.1 | 21.6 | −6.4% |
| jit | 103 | 97.9 | −5.1% |
| base64 | 8.77 | 8.40 | −4.2% |
| fileio | 23.1 | 22.4 | −2.9% |
| sort | 17.3 | 17.1 | −1.1% |
| sha256 | 14.9 | 14.7 | −1.0% |
| utf8 | 15.3 | 15.2 | −0.4% |
| **合计（不含启动）** | **272 ms** | **246 ms** | **−9.7%** |

墙钟同向：707 ms → 663 ms（−6.1%，墙钟在这台机器上会自己抖 ±13%，只看方向）。
另一轮 `--runs=5 --rounds=12`（60 样本）测得合计 CPU **−12.5%**、fileio **−3.9%**，
所有 phase 都是持平或变快，方向一致。

**结论：**

1. **默认推荐 `pgo=on` + `lto=off` + 钉住 `bun_ref`**。合计 CPU −9.7%，
   `http` / `json` / `regex` 两位数变快，`fileio` 不再回退，所有 phase 持平或更快。
2. **PGO 训练必须跑在目标 CPU 模型下**（`qemu -cpu core2duo`），不能跑在 AVX2 runner 上：
   否则运行期按 CPUID 分发的标量 fallback 会变成「冷代码按体积优化」，反而比非 PGO 慢。
   构建脚本会用稀疏 profile 里是否存在 fallback 内核来硬性把关。
3. PGO 与 LTO 不叠加：`pgo=on lto=on` 相对 `pgo=on lto=off` 是 **+0.6% CPU**（噪声内），
   所以别为了 LTO 多花 7 分钟构建和 2.3% 体积（见下一节）。
4. 训练成本很低：qemu 下插桩二进制跑 3 轮、每轮 guest 时间约 1.1 s，真正的代价是第二轮完整编译。
5. PGO 不改变指令集要求：产物照样过全量 ISA 审计（26 clusters / 97,744 fatal / 3 small clusters）
   和 `qemu -cpu core2duo` 门禁。

### 实测：ThinLTO（同一提交、同一 `-march`，只有 lto 不同）

以前这里写着「LTO 很可能撞 350 分钟上限」——那是推测，实测推翻了它。run 50570970948：

| 构建 | 参数 | 容器内构建耗时 | 产物大小 |
|---|---|---|---|
| A | `x86-64`, `lto=off` | **55 分钟** | 141.5 MB |
| B | `x86-64`, `lto=on` | **62 分钟** | 144.8 MB |

4 核 runner 跑得下，离 350 分钟上限还远；体积反而 **+2.3%**（跨 TU 内联把 `.text` 撑大了）。

性能用 `ci/bench-ab.mjs --runs=5 --rounds=12`（每个 phase 60 个样本，看 CPU 列）：

| phase | A CPU | B CPU | 变化 |
|---|---|---|---|
| json | 22.7 ms | 22.8 ms | +0.6% |
| utf8 | 16.1 | 15.6 | −2.8% |
| regex | 11.0 | 11.4 | +3.4% |
| sha256 | 15.3 | 15.3 | −0.2% |
| base64 | 9.16 | 9.32 | +1.7% |
| hash | 23.8 | 23.9 | +0.2% |
| sort | 17.6 | 17.7 | +0.5% |
| jit | 104 | 102 | −2.3% |
| fileio | 23.1 | 23.4 | +1.2% |
| http | 26.6 | 25.9 | −2.6% |
| **合计（不含启动）** | **274 ms** | **268 ms** | **−2.2%** |

**结论：在这颗 CPU 上 ThinLTO 是噪声级别的差异（−2.2%，每个 phase 都在 ±3.4% 以内），
不值得多花 7 分钟构建和 2.3% 体积。默认保持 `lto=off`。**

⚠ 这里有个方法论教训值得记下来。第一次测这组对比时只看墙钟，
得出的「regex −29.6%、base64 −25%、http −20.7%」看起来很漂亮——但那台机器
负载常年 5–6（2 核），**同一个二进制跟自己对打一次就能测出 −13% 到 −21%**。
换成 CPU 时间、再把样本从 27 提到 60，差异就消失了。凡是不到噪声底的"优化"都不算数。

### 实测：钉住上游比调 `-march` 重要得多

同一台 Celeron E3200 上，用 magpie 网关的典型负载（JSON / UTF-8 / 正则 / base64 / hash / SHA-256 / 排序）
绑核运行、各 5 轮取中位数，三份二进制对比（这组数字是早期手测的，用来定方向；
现在的基准脚本是上节的 `ci/bench.mjs`，两者负载不同，不能直接比绝对值）：

| 构建 | bun 提交 | `-march` | 相对总耗时 |
|------|----------|----------|-----------|
| A | `53b49df83`（12-13） | `x86-64` | 基准 |
| B | `2af5bdfce`（12-19） | `core2` | **+53%** |
| C | `d91bc8af3`（12-19） | `x86-64` | **+42%** |
| D | `53b49df83`（同 A） | `core2` | **+4.1%**（中位数）／**+8.6%**（最好成绩） |

拆开看：

- **C 对 A = +42%** → 几乎全部退化来自**上游 bun 本身**（12-13 → 12-19），与指令集无关。
  连 `sort`（不含 SIMD）都慢了 29%，说明是运行时层面的变化。
- ⚠ 注意 A 与 C 之间还有**第二个变量**：两者钉的 WebKit 也不同（A 是 `e565ef9f…`，
  C 是 `autobuild-98ba515…`）。所以「上游慢了 42%」是 **bun + JSC 的合计**，
  不能全记在 bun 头上；要做干净的 commit 矩阵，得固定 WebKit 再逐段换 bun。
  好消息是 ccache 的 key 里不含 `bun_ref`，同一份 WebKit 的候选提交可以共享
  WebKit/JSC 的目标文件，矩阵的主要代价只在 bun + Rust 那一半。
- **D 对 A = +4.1%（中位数）／+8.6%（最好成绩）** → 这是**唯一干净的一组**：同一个 bun 提交，
  只差 `-march`。`core2` 不但没有收益，在几个哈希/序列化热点上明显更慢：

  | 指标 | A `x86-64`（最好） | D `core2`（最好） | 变化 |
  |---|---|---|---|
  | hash | 1.7 ms | 3.2 ms | **+88%** |
  | json | 8.6 ms | 15.4 ms | **+79%** |
  | sha256 | 7.6 ms | 11.1 ms | +46% |
  | base64 | 7.9 ms | 10.7 ms | +35% |
  | regex | 5.3 ms | 7.1 ms | +34% |
  | sort | 193.4 ms | 200.2 ms | +3.5% |
  | utf8 | 13.9 ms | 11.3 ms | −19% |

**结论：**

1. **想要快，就钉住一个跑得快的 bun 提交**（`bun_ref`）。上游 6 天就让这套负载慢了约 40%，
   这个杠杆比指令集大一个数量级。
2. **`-march` 保持 `x86-64`。** 沿用 `-march=x86-64` 的原判断是对的：打开 SSSE3 在这颗
   Celeron 上没有收益，反而让 `hash`/`json`/`sha256`/`base64` 这些热点变慢——很可能是 SSSE3
   分支的实现更适合新 CPU 的流水线。`core2` 保留为可选项，但不要默认打开。

`bun_ref` 的写法：`53b49df83`（短 SHA）、`53b49df8318150f1acc5bbdbe88488d151d937f0`（完整 SHA）、
`bun-v1.5.0`（tag）、`main`（分支）都可以。`actions/checkout` 不收短 SHA，所以工作流里先用
GitHub API 把它展开成完整提交再检出；解析不到时才原样传给 checkout。

全程约 **2–4 小时**（首次、`lto=off`）；WebKit 源码编译是耗时大头。命中缓存的重复构建快得多。

### 输入 / 依赖（容器内）

`pacman` 安装：`base-devel cmake git go libiconv libtool make pkgconf python rustup sed unzip ruby ruby-erb ruby-rake llvm clang lld ccache nodejs npm binutils icu sqlite bison flex gperf perl ninja which diffutils curl wget xz zstd`，以及 `qemu-user-static`（拿不到则退 `qemu-user`）。

关键版本约束：

- **LLVM 23.1.x**（Bun 构建系统强制 `>=23.1.0 <23.1.99`）
- **Rust**：由 `rust-toolchain.toml` 指定的 nightly，`rustup` 自动安装
- **Ruby**：WebKit 代码生成需要 `erb`；Arch 把 `erb`/`rake` 拆成 `ruby-erb`、`ruby-rake`，必须显式装

---

## 产物

- Artifact 名：**`bun-<march>[-lto][-pgo]-baseline`**
  - 最快产物：**`bun-x86-64-pgo-baseline`**（`pgo=on`、`lto=off`、钉住 `bun_ref`）
  - 快速验证用：`bun-x86-64-baseline`（`pgo=off`）
- 内含：`bun`（已 strip）+ `SHA256SUMS`（ISA 审计报告在 job summary 里，`/work/isa-audit.txt`）
- 构建目录里的未 strip 版本：`bun/build/release-local/bun`（PGO 时是 `bun/build/pgo-use/bun`；
  训练用的是**未 strip** 的 `build/pgo-gen/bun-profile`，原因见 PGO 一节）
- 实测版本：**Bun 1.5.0**

---

## 验证与使用

### 指令集审计（在真机上跑一遍最踏实）

```bash
# 全量静态扫描；命中会给地址和反汇编。--dynamic 再叠 qemu core2duo 的运行时语料
./ci/audit-isa.sh ./bun --dynamic

# CI 用的门禁语义：只允许 CPUID 分发块，别的地方不许有
./ci/audit-baseline.sh ./bun
```

门禁的三个界（簇数 / 单簇大小 / 总和 + `.text` 前 2.5 MiB 干净）见「原理 / 构建管线」第 5 条。
真机上有 CPUID 分发的代码不会被执行，所以「有命中」不等于「会崩」；但**bun 自己的代码**里
出现 SSE4.2/AVX 就是真 bug。

### 本地验收（推荐先跑这个，比等 CI 快）

```bash
./ci/verify-baseline.sh /path/to/bun
```

它会：
1. 打印 `file` / 体积 / sha256；
2. 静态统计 SSE4.2、AVX 助记符（仅供参考）；
3. 用 `qemu -cpu core2duo` 实跑 `--version` 和一段 JS 冒烟（UTF-8 / 正则 / JSON / hash / SHA-256 / base64）；
4. **自检门禁本身**：编一个 `popcnt` 探针，确认它在这个 CPU 模型下会挂——防止门禁形同虚设。

退出码 0 = 通过。

> `QEMU` / `QEMU_CPU` 环境变量可覆盖；没装 qemu 时脚本会退化为静态检查并提示。

### 真机判据

最终仍以**目标机器原生运行**为准：

```bash
./bun --version
./bun -e 'console.log(JSON.stringify({s:"中文🙂"}), new Bun.CryptoHasher("sha256").update("x").digest("hex"))'
```

本机实测对比（同一份 500 万次循环工作量）：

| 指标 | 原生 bun | qemu 模拟 | 提升 |
|------|----------|-----------|------|
| 启动 `--version` | 0.08s | 0.82s | ~10× |
| 完成同样计算 | 260ms | 3659ms | ~14× |
| 消耗 CPU 时间 | 102ms | 2216ms | 省 ~22× |

### 部署（以 magpie 为例）

1. 下载 artifact，把 `bun` 放到稳定路径，例如 `~/.local/share/magpie-native/bun`（`chmod +x`）。
2. 校验收到的文件：`sha256sum bun` 与 `SHA256SUMS` 比对。
3. 新建轻量包装 `~/.local/bin/magpie-bun`（设置 `BUN_INSTALL_CACHE_DIR` 后 `exec` 原生 bun）。
4. 把 `MAGPIE_BUN` 指向该包装：
   - 图形自启动项：`~/.config/autostart/magpie.desktop` 的 `Exec=env MAGPIE_BUN=... magpie tray`
   - shell：`~/.bashrc` 里 `export MAGPIE_BUN=...`
   - 改完自启动项要 `systemctl --user daemon-reload && systemctl --user restart app-magpie@autostart.service`
5. 旧 qemu 包装保留作回退。

> 换 bun 后，正在运行的服务**必须重启**才会用上新二进制；插件宿主是它的子进程，重启父进程才会一起换。

#### 运行时开关：只有两个值得开，而且都是环境变量

同一台机器上（`taskset -c 0`，CPU 时间 5 次中位数）量过一圈 bun 的运行时开关，
结论是**大部分没用，个别还有害**：

| 开关 | 结果 | 结论 |
|---|---|---|
| `MIMALLOC_ALLOW_THP=1` | CPU −3.2%，RSS +2.5% | **唯一稳定为正的**，写进包装脚本 |
| `MIMALLOC_PURGE_DELAY=-1` | CPU −2.1%，RSS 上升 | 拿内存换 CPU，内存够就开 |
| `--smol` | CPU **+3.0%**，RSS **+5%** | 反效果，别用 |
| `BUN_JSC_useJIT=0` | CPU **+37.6%**（regex +245%） | 绝对不要关 JIT |
| `BUN_JSC_useConcurrentJIT=0` / `numberOfGCMarkers=1` | −1.7% / −3.2% | 与噪声同量级，不当结论 |

包装脚本示例：

```bash
#!/bin/sh
export MIMALLOC_ALLOW_THP=1
export MIMALLOC_PURGE_DELAY=-1
export BUN_INSTALL_CACHE_DIR="$HOME/.cache/bun"
exec "$HOME/.local/share/magpie-native/bun" "$@"
```

顺带一个反直觉的结论：**启动不是瓶颈**。`--version` 约 59 ms CPU / 71 MB RSS，
`-e 1` 约 74 ms / 96 MB。常驻服务想变快只能靠热路径和代码布局（PGO/LTO），
所以别把时间花在压缩启动上。

---

## 常见问题 / 踩坑记录

- **`error: no member named 'contains' in namespace 'std::ranges'`**
  C++23 特性需 GCC 15+ 的 libstdc++；且 `std::ranges::contains` 定义在 `<algorithm>`。Ubuntu 24.04 的 gcc-14 不满足。

- **`error[E0080]: evaluation panicked: failed to slice string ... env::GIT_SHA_SHORT`**
  容器以 root 运行、工作区文件属 runner 用户，git 报 “dubious ownership” 拒读，`getGitRevision()` 回退成 `"unknown"`（7 字符），Rust 侧 `SHA.split_at(9)` 越界 panic。修复：`git config --global --add safe.directory '*'`。

- **`cannot load such file -- erb (LoadError)`**
  Arch 把 `erb` 从 ruby 核心拆出。修复：装 `ruby-erb`（及 `ruby-rake`）。

- **qemu 冒烟失败，但真机能跑**
  通常是 ABI 问题：在宿主机上用 `-L /` 会套宿主 glibc。修复：在同一 Arch 容器内跑 qemu（本仓库已如此）。

- **qemu 报告非法指令**
  说明补丁没生效或目标选错。检查 `flags.ts` 里的 `-march=`，并用 `./ci/verify-baseline.sh` 复现；注意 `Penryn` 模型比 Celeron 宽松，别用它当门禁。

- **`Clone WebKit` 步骤 1 秒就红（`git fetch origin a` 之类的怪 refspec）**
  上游把 `WEBKIT_VERSION` 从裸 40 位 SHA 改成了发布标签：`"autobuild-<sha>"`。
  原来那句 `grep -oP 'WEBKIT_VERSION = "\K[0-9a-f]+'` 在 `autobuild-…` 上只会匹配到首字母 `a`，
  于是 `git fetch` 拿着 `a` 去拉，秒失败（run #11 就是这么挂的）。
  现在分两步：先用 `sed` 取整个字符串字面量，再用 `grep -oE '[0-9a-f]{40}'` 从里面抠 commit；
  取不到 40 位就显式报错，不会静默传空值。克隆时优先拉 `refs/tags/<标签>`，
  退回裸 commit，最后才全量 fetch，并且**校验拿到的 commit 与钉住的值一致**。

- **`WEBKIT_VERSION` 又变格式了**
  只看一处：`scripts/build/deps/webkit.ts` 的 `WEBKIT_VERSION`。解析规则与校验都在
  workflow 的「Resolve WebKit commit」和「Clone WebKit」两步里，改那两处即可。
  本地源码构建仍受支持（`release-local` → `webkit: "local"` → `$BUN_WEBKIT_PATH`），
  但检出必须包含支持 AoT 的 JavaScriptCore。

- **ccache 命中率很低**
  确认 `clang` 解析到的是 `/usr/local/lib/ccache-shims/clang`（`command -v clang`），且 `CCACHE_DIR` 在挂载卷上（本仓库用 `/work/.ccache`）。构建目录路径变化由 `CCACHE_BASEDIR` + `CCACHE_NOHASHDIR` 抹平；WebKit 大量 `__DATE__/__TIME__` 靠 `CCACHE_SLOPPINESS` 放过。

- **PGO 训练跑完，但 `/work/pgo` 里一个 `.profraw` 都没有**
  bun 结束进程走 `quick_exit()`，而 compiler-rt 的 profile runtime 是在 `atexit` 里写文件的，
  `quick_exit` 不跑 `atexit`。这不是构建参数的问题，加什么编译开关都没用。
  修复是 `ci/pgo-flush.c`：`LD_PRELOAD` 拦截 `quick_exit`/`_exit`，先把
  `__llvm_profile_write_file()` 调一遍（符号在 `.symtab` 里，`dlsym` 找不到）。
  现在训练步骤强制带上它，并在合并前检查文件数；数量为 0 会直接带诊断信息失败。

- **PGO 产物在目标机上 `fileio` 反而变慢（+20~26%），加厚 file IO 训练也没用**
  训练跑在带 SSE4.2/AVX2 的 GitHub runner 上，simdutf 按 CPUID 选中 AVX2 内核；
  目标 Core 2 真正执行的 `simdutf::fallback::implementation` 计数为 0，
  被 `-fprofile-use` 当成冷代码按体积优化（`utf8_length_from_utf16le` 的 SSE2 自动向量化循环消失）。
  修复：训练改在 `qemu -cpu core2duo` 下跑（与运行时门禁同一模型），并在合并 profile 后
  断言其中包含 `simdutf::fallback::implementation::utf8_length_from_utf16le`。
  详见「PGO：按真实负载优化」与「实测：PGO」。

- **内存不足 / 超时**
  调低 `jobs`，或保持 `lto=off`，或改用 larger runner / self-hosted。

- **改了脚本但行为没变**
  ccache / WebKit 缓存键包含脚本哈希与 `march`/`lto`；改动后键会变，属正常。若想强制全量，把 `use_cache` 设为 `false`。

---

## 仓库结构

```
.
├── .github/workflows/build-bun-baseline.yml   # CI：宿主准备 + 缓存 + 容器内构建 + 门禁 + 产物
├── ci/build-arch.sh                            # 容器内：装依赖 + ccache + 预检 + 编译（含 PGO 两轮）+ 门禁 + 打包
├── ci/pgo-flush.c                              # LD_PRELOAD：bun 用 quick_exit 退出，靠它把 .profraw 刷出来
├── ci/pgo-train.mjs                            # PGO 训练负载（贴近网关的真实路径）
├── ci/audit-isa.sh                             # 全量指令集审计（扫描每个可执行段，命名命中地址）
├── ci/audit-baseline.sh                        # 审计的 CI 门禁：只放行 CPUID 分发块，其余不许有
├── ci/bench.mjs                                # 可复现基准（单二进制）
├── ci/bench-ab.mjs                             # 可复现基准（两个二进制交叉跑 A/B）
├── ci/verify-baseline.sh                       # 可本地跑的验收（qemu -cpu core2duo 实跑）
├── .gitignore
└── README.md
```

---

## 致谢与说明

- 构建流程基于 [oven-sh/bun](https://github.com/oven-sh/bun) 官方 `scripts/build.ts` 与 `scripts/build/*`。
- WebKit 来自 [oven-sh/WebKit](https://github.com/oven-sh/WebKit)。
- 本仓库仅包含构建脚本，不含任何二进制产物或凭据。脚本按现状提供，供在老旧 x86-64 硬件上构建 Bun 参考使用。
