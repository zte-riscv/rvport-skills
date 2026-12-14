# llvm-mca 分析指南（mca_guide）

本文是 `riscv-optimize` 技能的 llvm-mca 操作细则：输出解读、瓶颈判读、常见优化方向、GCC 管线清洗与常见陷阱。度量口径与禁令见 [perf_measure.md](perf_measure.md)。

## 1. llvm-mca 是什么、能做什么

`llvm-mca` 基于 LLVM MC 层做**静态**吞吐模拟：输入一段 RISC-V（含 RVV）汇编，按 `-mcpu` 指定的调度模型输出 IPC、吞吐周期下限、端口压力与指令级时间线。

- 运行在**开发机**（x86_64 / aarch64 等），输入是 **RISC-V 目标 ISA** 的汇编文本；不需要 RISC-V 真机或 QEMU 内安装。
- 静态分析不执行指令——它回答"这段指令序列在该微架构模型上最快多快、卡在哪"，不回答"你的数据 cache 命中率多少"。后者归动态度量（L2/L3，见 perf_measure.md）。

## 2. 安装（公版 LLVM）

要求 **LLVM ≥ 22**（公版调度模型 `sifive-p870`/`sifive-p670`/`spacemit-x60` 等齐备，且与 SKILL.md 第 3 节发射宽度表实测版本一致；注意 `sifive-p650`/`andes-nx45iv` 是常见误写，真名为 `sifive-p670`/`andes-nx45`）。三种方式任选：

```bash
# 方式1：技能脚本（幂等，公网 LLVM 官方发布，LLVM_MCA_URL 可覆盖为私有镜像）
bash <skill_root>/resources/llvm_mca_env.sh

# 方式2：系统包
apt install llvm             # Debian/Ubuntu（版本以发行版为准，需 ≥ 22；不够则用方式1脚本）
dnf install llvm             # RHEL 系

# 方式3：从 llvm.org/releases 下载对应平台 release，取 bin/llvm-mca
```

验证：`llvm-mca --version`。交叉比对：llvm-mca 与所用交叉编译器的 LLVM 版本不必完全一致，但差距过大时部分新扩展指令可能无法识别。

## 3. 构造 llvm-mca 输入

### 3.1 从 C/intrinsic 源得到 `hot.s`（GCC 管线 + 清洗）

GCC（GNU as 语法）与 LLVM MC 解析器存在伪指令/注释差异，**必须清洗**：

```bash
riscv64-unknown-linux-gnu-gcc -O3 -S -march=rv64gcv_zbb_zbc -mabi=lp64d foo.c -o - \
  | bash <skill_root>/scripts/clean_asm_for_mca.sh - - > hot.s
```

清洗规则（脚本逐条可解释）：删除 GNU 描述性伪指令（`.attribute/.file/.loc/.size/.type/.ident/.section/.p2align/.option` 等段描述与调试信息）与 `.cfi_*` 行；`.text` 内行尾 `/* */` 转 `//`；保留标签（llvm-mca 用它们识别循环边界）。

- `-march`/`-mabi`/`-mcmodel` 必须与工程真实构建**完全一致**，`-O` 级别同理。
- 若用交叉 clang：`clang -O3 -S --target=riscv64-unknown-linux-gnu -march=... foo.c -o -` 输出即 LLVM 语法，无需清洗；clang 与 llvm-mca **同版本线（≥ 22）**。

### 3.2 圈定热点区间

只截取**最小热点循环**所在片段，避免整文件喂入。用 LLVM-MCA 注释圈定：

```asm
# LLVM-MCA-BEGIN hot_loop
vsetvli t0, a0, e32, m4, ta, ma
vle32.v v4, (a1)
vle32.v v8, (a2)
vadd.vv v12, v4, v8
vse32.v v12, (a3)
sub     a0, a0, t0
slli    t0, t0, 2
add     a1, a1, t0
add     a2, a2, t0
add     a3, a3, t0
bnez    a0, hot_loop
# LLVM-MCA-END hot_loop
```

也可用 `llvm-objdump -d` 从编译产物截取循环片段；注意 llvm-mca 对 **LLVM 汇编语法**最友好，GNU 风格反汇编文本可能需要手工整理。

### 3.3 注释格式警告（最高频报错）

LLVM MC 解析器在 `.text` 段内**不支持** C 风格行尾注释，会导致 `unexpected token` 错误：

```asm
vadd.vv v2, v0, v0  // byte-reverse   ✅ 正确
vadd.vv v2, v0, v0  /* byte-reverse */ ❌ 错误（.text 段内）
```

文件头部（`.text` 之前）的多行 `/* ... */` 块通常不受影响。无法修改源文件时可用 `--skip-unsupported-instructions=parse-failure` 跳过解析失败的行（会丢失对应指令的分析）。

## 4. 参数对齐

- `-mtriple`：与交叉产物一致（`riscv64-unknown-linux-gnu` 与 `riscv64-none-elf` 不可混用）。本技能文档统一写完整形式；裸 `riscv64` 虽可用（实测对 `lla`/`tail` 等 relax 伪指令的展开与完整形式无差异），但风格统一可避免与产物 triple 不一致的隐患。
- `-mcpu`：调度模型选择，见 SKILL.md 第 3 节的公版模型表；**不要用 `generic`/`generic-rv64`**（RISC-V 目标无调度模型，报错退出）。`llvm-mca -mtriple=riscv64-unknown-linux-gnu --mcpu=help` 列出全部可用值。
- `-mattr`：与 `-march` 中启用的扩展对应（`+v`、`+zvbc`、`+zvbb` 等）；扩展名不确定时以编译器接受为准（`-march=rv64gcv` 编译通过即说明扩展存在），或在 LLVM 文档/RISC-V 规范中查证。
- `--iterations=N`：模拟 N 次循环迭代，默认 100 足够；短循环可加大让流水线填满。
- 深度分析：`--bottleneck-analysis --all-views --timeline`。

## 5. 输出解读

### 5.1 关键指标

| 指标 | 含义 | 理想范围 |
|---|---|---|
| **IPC** (Instructions Per Cycle) | 每周期执行指令数；越高越好 | 接近 Dispatch Width 为优 |
| **Block RThroughput** | 单次循环迭代的吞吐周期下限 | 越低越好 |
| **Total Cycles** | N 次迭代的总周期 | 用于优化前后对比 |
| **Dispatch Width** | 处理器每周期最大派发微操作数 | 由 `-mcpu` 决定，不可改 |
| **uOps Per Cycle** | 每周期派发的微操作数 | 越接近 Dispatch Width 越好 |
| **Resource Pressure** | 各执行端口的占用率 | 无单一端口过载（<80%） |

### 5.2 瓶颈判断

1. **IPC 远低于 Dispatch Width** → 存在数据依赖或资源瓶颈；查看 `Dynamic Dispatch Stall Cycles` 定位停顿来源。
2. **某个 Resource Pressure 列值极高** → 对应端口过载；考虑用等价低压力指令替换。
3. **Average Wait times 中 Ready 等待时间长** → 调度器压力；考虑指令重排。
4. **`No resource or data dependency bottlenecks`** → 已接近该 CPU 模型的理论最优。

## 6. 常见优化方向（小步、可回归）

- **依赖链 / 关键路径过长**：重排、拆分累加链、多累加器（拆成 2~4 个独立累积链轮换）、适度展开或软件流水。
- **端口或资源压力**：减少不必要变宽/变窄、跨 lane shuffle；换等价低压力指令形态。
- **RVV 特有**：合并或外提 `vsetvli`（循环内同 vtype 重复设置是高频劣化点）；减少 SEW/LMUL 频繁切换；批处理同配置向量段；用 `vlseg`/`vsseg` 段加载存储减少 LSU 指令数；调整 LMUL 提高向量寄存器利用率；注意向量寄存器溢出（`vle/vs` 打到栈地址即溢出信号）。
- **访存**：对齐与批量加载、减少标量-向量往返、避免非必要的 gather/scatter。

每轮只改一类问题，改完即回归（正确性 + L2 指令数），便于归因。

## 7. 优化终止条件

三条件**同时满足**时可认为该轮优化已足够（相对所选 `-mcpu` 模型）：

1. IPC 达到 Dispatch Width 的 **70% 以上**；
2. Block RThroughput 连续两轮差距 < 5%；
3. 输出 `No resource or data dependency bottlenecks`。

注意：llvm-mca 是**静态模型**，终止条件表示"该指令序列在此调度模型下已接近最优"，不代表真机达到最优（cache/TLB/分支真实行为不在模型内）——最终结论仍需 L2/L3 动态数据支撑。

## 8. 交叉编译器版本注意

- GCC 汇编与 LLVM MC 的差异由清洗脚本处理；GCC 版本对 RVV intrinsic 的支持要求 ≥ 12（建议 13+）。
- 若交叉编译器为 LLVM 21 及以下，部分新扩展指令与调度模型可能与 llvm-mca（≥22）不一致——保持两侧同版本线（≥22）。
- 可通过 `llvm-mca --version` 和 `riscv64-unknown-linux-gnu-gcc --version` 交叉比对，记录进结果 `env` 字段。
