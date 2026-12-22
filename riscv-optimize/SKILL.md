---
name: riscv-optimize
description: RISC-V（含 RVV 1.0）热点性能分析与优化技能：对迁移后的 RISC-V 代码（手写汇编或 RVV intrinsic 编译产物）做 llvm-mca 静态吞吐/瓶颈分析，多热点可并行，A/B 多方案择优，每轮优化后必须正确性回归 + 动态指令数回归。独立运行（输入为热点函数清单或汇编片段），也可衔接 riscv-migrate/riscv-verify 的产出。禁止 QEMU wall-clock 与跨架构时间比作为性能证据。
---

# RISC-V 热点性能分析与优化（riscv-optimize）

> **架构：主 Agent 编排 + 热点级分析 Subagent**

主 Agent 枚举热点、分派分析、统一实施优化并验收回写；每个热点由一个分析 Subagent（`riscv-asm-analyzer`）用 `llvm-mca` 做静态分析并返回优化建议。**只有主 Agent 可以写入结果记录**（本技能默认写 `<project_root>/optimize_result.json`，衔接 riscv-migrate 时写其 `scan_result.json` 的 `perf` 字段）。

## 输入与前置条件

本技能**独立可用**，满足以下任一即可启动：

1. **独立模式**：用户指定热点函数/代码区间（文件路径 + 行号，或函数名）与编译参数（`-march`/`-mabi`/`-mcpu`）。产出写入 `<project_root>/optimize_result.json`。
2. **衔接 riscv-scan/riscv-migrate 产物**：`scan_result.json` 存在且目标条目 `status="DONE"`。热点按条目 `tier`（hot > warm > cold）与既有 `perf` 数据排序，产出回写条目 `perf` 字段。

> **字段来源说明**：`tier`/`perf` 是扫描器（`riscv_scan.py`）实际输出、sample（`expected_scan_result.sample.json`）收录的字段，但**尚未写入 schema 权威文档**（`project_scan.md`/`scan_result_protocol.md`）——这是 riscv-scan 侧的文档缺口。读取时按"扫描器实际输出优先"，缺 `tier` 的条目视为 `warm`；`scan_result_protocol.md` 补齐前，本技能对这两个字段的读写约定以本节与本文件第 6 节为准，并**不声明**"schema 兼容"（协议未定义，谈不上兼容）。

> **跨技能写入权**：`scan_result_protocol.md` §5.1 的写入者表尚无 riscv-optimize 角色。本技能遵循同一原则行事——**只有本技能主 Agent 写 `perf` 字段**（Subagent 只读只返回），写入时机在回归验证后，且**不改条目的 `status`/`marking` 现有语义**。对 `marking` 的写入规则（消除下游解析风险）：性能结论**只写 `perf` 字段**；`marking` 仅在条目此前为空时写一次性短语 `性能：<一句话>（perf 字段见详情）`；条目 `marking` 非空时**只在末尾以 `；性能：…` 追加**，不改既有文本、不使用协议 §4.4 既有语汇。下游技能若按语汇前缀解析 `marking`，`性能：` 前缀不在其语汇表内应被忽略——该容忍性是 riscv-scan 协议侧需要补充声明的事项（已列入「与其他技能的衔接」）。若 migrate/verify 会话与本技能会话并发写同一 JSON，由用户保证串行（协议 §5.1 既有约束）。

最低前置：迁移/改动的 RISC-V 源码可编译，正确性已验证（QEMU 或真实硬件输出一致）。**本技能不负责正确性验证本身**——每轮优化后的回归测试沿用既有测试程序，输出必须与优化前一致。

## 平台运行模式（RvPort AI 迁移执行器）

容器内存在 `/app/input/scan_result.json` 即进入平台模式（RvPort AI 迁移执行器工作区，RISC-V 性能优化第三步）。此时：

### 工作区与读写边界

| 路径 | 内容 | 读写 |
| ---- | ---- | ---- |
| `/app/input/scan_result.json` | 平台投影的 kb-scanner v2 产物（迁移后状态，含 DONE 条目与 `tier` 排序依据） | **只读** |
| `/app/source/` | 迁移后的 RISC-V 源码快照（可编译，正确性已由构建验证收口） | **只读**（热点提取与回归编译在此树进行） |
| `/app/output/optimize_result.json` | 增强结果唯一落点（§6.1 schema，独立模式形态） | 可写（主 Agent 专属） |
| `/app/output/build/` | 交叉编译/llvm-mca/QEMU 回归的临时产物目录 | 可写 |

### 平台模式特有条款

- **衔接模式落地**：平台保证 `scan_result.json` 内存在 `status="DONE"` 条目（构建验证 PASS 是发起前置），热点枚举按 §输入与前置条件 的衔接模式执行——`tier`（缺省 warm）+ 既有 `perf` 排序；优化结论**写 `/app/output/optimize_result.json`**（不回写输入的 `perf` 字段——输入只读，回写由平台读取落盘产物后另行处理）。
- **无交互对象**：正文的「向用户说明并停止」类条款按失败表执行。
- **输入预检**：仍执行 `validate_enhanced_result.py` 同级的输入检查——检查 `scan_result.json` 可解析、`schemaVersion` 为 2.0、存在 `status="DONE"` 条目；失败 → `FAIL: INPUT_INVALID`。
- **llvm-mca 安装**：执行器镜像已预装 llvm-mca（构建期 `apt install llvm-22` 或镜像层预置，`LLVM_MCA_URL` 覆盖路径同样生效）；主 Agent 仍需 `llvm-mca --version` 验证 ≥ 22 与 `--mcpu=help` 包含目标 CPU。镜像内缺失时按失败表返回 `FAIL: INTERNAL_ERROR`（容器禁网，§2 的公网下载不可用，不得尝试）。
- **正确性回归基线**：平台在 `/app/input/` 附带构建验证已通过的测试程序清单（`scan_result.json` 的条目 `verify` 证据）；回归沿用同一组测试，输出必须与优化前一致。QEMU 用户态模拟可用（镜像含 qemu-riscv64）；TCG insn plugin 探测失败时按 perf_measure §3.2 退回 `rdinstret` 差分。
- **stdout 单行合同**（最后一行）：全部完成（含兜底退出）→ `DONE`；前置不满足或内部失败 → `FAIL: <原因码>`。正文其他摘要输出照常给出（stdout 非末行）。
- **Subagent 派发**：执行器镜像 pi ≥ 1.10 且已安装 pi-subagents 扩展——Analyzer 子代理按正文建议并发 ≤ 4 派发；无并发条件时（扩展缺失/版本不足）退回主 Agent 逐热点顺序亲为，处理完一个热点再开下一个。

### 平台模式失败表

| 发现位置 | 处置 | 出口 |
| -------- | ---- | ---- |
| `/app/input/scan_result.json` 缺失/不可读/无 DONE 条目 | 不代跑 | `FAIL: INPUT_MISSING` / `FAIL: INPUT_INVALID` |
| llvm-mca 缺失或版本 < 22（容器禁网不得尝试下载） | 如实报告 | `FAIL: INTERNAL_ERROR` |
| 全部热点连续 2 轮门禁不过且兜底退出 | 兜底产出照常写（§5 收敛兜底） | `DONE`（`conclusion` 写明收益收敛） |
| 输出超限或写失败 | 终检不通过 | `FAIL: OUTPUT_LIMIT_EXCEEDED` |
| 其余内部错误 | 如实报告 | `FAIL: INTERNAL_ERROR` |


## 度量体系（三级，口径权威见 references/perf_measure.md）

| 级别 | 手段 | 环境 | 决定性 | 用途 |
| ---- | ---- | ---- | ------ | ---- |
| **L1 静态** | `llvm-mca`（IPC / Block RThroughput / Resource Pressure） | 开发机 | 是 | 快速门禁、深度迭代、A/B 择优判据 |
| **L2 动态指令数** | QEMU TCG insn plugin（权威）或 `rdinstret` 差分（同进程 A/B 快速校验） | QEMU 或真机 | 是（同环境 A/B 内） | 热点排序、RVV 版 vs 标量版整体收益确认 |
| **L3 真机周期** | `rdcycle` 差分中位数或 perf | 真机（如有） | 补充 | 最终验收参考；无真机省略并标注 |

**核心禁令**：禁止用 QEMU wall-clock 或跨架构（x86 原生 vs RV）时间比作为性能证据；性能表述一律为**同目标标量基线对比**（详见 references/perf_measure.md）。

## 工作流程

```text
主 Agent 枚举热点（tier 排序 / 用户指定）
  → 每个独立热点分配一个 riscv-asm-analyzer（可并行）
  → 并行输出基线和优化建议
  → 主 Agent L1 快速门禁（perf_measure.md §6）
      ├─ 不过 → OPTIMIZE_REFLOW：同热点重开一轮 Analyzer（附失败原因）
      │          连续 2 轮门禁不过 → 放弃该热点向量方案，保留标量实现
      └─ 过 ↓
  → 主 Agent 汇总择优后统一实施（必要时 A/B 多方案择优）
  → 正确性回归 + L2 指令数回归（按批执行）
      ├─ 某条目 L2 指令数上升 → 回退该条目（OPTIMIZE_REFLOW 第二触发点）
  → 收敛判定（三终止条件 / 兜底退出，见 §5）
  → 主 Agent 统一写入结果记录（optimize_result.json 或 scan_result.json.perf）
```

> `OPTIMIZE_REFLOW` 是**主 Agent 内部调度令牌**（不进入 Analyzer 返回协议）——触发"同热点重开一轮分析"；Analyzer 自身只用 `READY_FOR_VERIFY` / `NO_WORK_NEEDED` / `BLOCKED` / `FAILED` 四种返回状态。

### 1. 提取热点汇编（`hot.s`）

- 手写 `.S` 文件可直接作为输入；含 GNU 伪指令时先经清洗（见下）。
- C/intrinsic 源：交叉编译器 `-S` 输出管道经 `scripts/clean_asm_for_mca.sh` 清洗后喂 llvm-mca：

```bash
riscv64-unknown-linux-gnu-gcc -O3 -S -march=... -mabi=... foo.c -o - \
  | bash <skill_root>/scripts/clean_asm_for_mca.sh - - > hot.s
llvm-mca -mtriple=riscv64-unknown-linux-gnu -mcpu=<cpu> -mattr=+v,... --all-stats < hot.s
```

清洗脚本剔除 GNU 描述性伪指令（`.attribute/.size/.type` 等）与 `.cfi_*`，并把 `.text` 内行尾 `/* */` 转 `//`（LLVM MC 解析器不支持前者，直接喂入会 `unexpected token` 报错）。**注释格式警告：`.text` 段内禁止行尾 `/* */`，只允许 `//` 或 `#`。**

- flags 必须与工程 `-march`/`-mabi`/`-mcmodel` 完全一致；`-O` 级别必须与工程真实构建一致，否则分析的汇编与产物不符。llvm-mca 的 `-mattr` 必须覆盖工程 `-march` 启用的全部扩展（如工程用 `zvbb`/`zvbc`，`-mattr` 里也要 `+zvbb/+zvbc`），漏配会让对应指令解析失败。交叉编译器 GCC ≥ 12（建议 13+，RVV intrinsic 支持要求，见 mca_guide.md §8）。
- 若使用交叉 clang（**≥ LLVM 22，与 llvm-mca 同版本线**——低版本 clang 的伪指令展开/调度相关输出与 llvm-mca ≥ 22 不一致），可直接 `clang -O3 -S` 管道省略清洗。

### 2. 安装 llvm-mca（主 Agent 职责，分派前完成，不要询问用户）

**安装是主 Agent 的编排职责**——在分派任何 Analyzer 之前完成。职责唯一化（而非并发防御）：Analyzer 只检测、缺失即返回 `BLOCKED`，不具备安装能力；安装脚本自身另有 flock 防护作为纵深冗余：

```bash
bash <skill_root>/resources/llvm_mca_env.sh
```

脚本幂等：按 `uname -m` 从**公网 LLVM 官方发布**下载对应平台的 llvm-mca 单文件（可用 `LLVM_MCA_URL` 环境变量覆盖为私有镜像），解压到 `<skill_root>/resources/llvm-mca/bin/`，并生成 `<skill_root>/resources/env.sh` 加载器。版本要求：**LLVM ≥ 22**（与本文件第 3 节表格数据的实测版本一致；RVV 1.0 intrinsic 与 Zvbb/Zvbc 等扩展的解析与调度模型完整）。`llvm-mca --version` 验证。

也可用系统包管理器安装（如 `apt install llvm-20` 系列以上 / `dnf install llvm`），只要 `command -v llvm-mca` 可用且版本 ≥ 22。

> **产物落位**：默认落在技能目录内（技能自包含，git 仓库应把 `resources/llvm-mca/` 与 `resources/env.d/` 加入 `.gitignore`）；多技能共享缓存时设 `RISCV_ASSET_ROOT` 指向共享目录（与 riscv-migrate 同机制），脚本自动落位到 `${RISCV_ASSET_ROOT:-<skill_root>/resources}/llvm-mca/`。

### 3. `-mcpu` 选择（必须用公版 LLVM 自带的调度模型）

| `-mcpu` 值 | 微架构类型 | 发射宽度（Dispatch Width，LLVM 22 实测） | 适用场景 |
| --- | --- | --- | --- |
| `sifive-p870` | 六发射乱序（RVV 1.0） | 6 | 高性能乱序核评估（首选默认） |
| `sifive-p670` | 四发射乱序（RVV 1.0） | 4 | 乱序核通用基线 |
| `spacemit-x60` | 双发射乱序（RVV 1.0） | 2 | SpacemiT X60 平台 |
| `sifive-x280` | 双发射顺序核+向量 | 2 | 重度 RVV 场景（顺序核+向量） |
| `andes-nx45` | 双发射顺序核+向量 | 2 | Andes N45 系列平台 |
| `sifive-u74` | 双发射顺序（无 RVV） | 2 | 标量基线评估 |

> 发射宽度以本机 `llvm-mca -mtriple=riscv64-unknown-linux-gnu -mcpu=<cpu> -mattr=+v --all-stats` 输出的 `Dispatch Width` 为准（不同 LLVM 版本的调度模型可能微调：**p870 在 LLVM 20.x 为 4 发射、22.x 起为 6 发射**——要求 ≥ 22 即为与表格对齐）；终止条件与择优判据里的 Dispatch Width 一律取**本次分析的实测输出值**，不硬编码表中数值。

**选择优先级**：用户显式指定 > 目标部署芯片匹配 > `sifive-p870`（乱序默认）/ `sifive-p670`（保守基线）。**不要用 `generic`/`generic-rv64`**（RISC-V 目标无调度模型，llvm-mca 报错退出）。不要用顺序核模型分析应在乱序核上运行的代码（反之亦然）——两者对同一组向量指令的延迟/吞吐建模差异巨大。

**⚠️ 静默降级陷阱（必须检查）**：llvm-mca 对**不认识的 `-mcpu` 不报错退出**——只打 `'<name>' is not a recognized processor for this target (ignoring processor)` 警告并输出**空结果**。因此每次分析必须：
1. 校验 CPU 名在 `llvm-mca -mtriple=riscv64-unknown-linux-gnu --mcpu=help` 列表中（历史教训：`sifive-p650`、`andes-nx45iv` 都是常见误写，真名是 `sifive-p670`、`andes-nx45`）；
2. 检查输出非空且含 `Dispatch Width` / `IPC` 行——空输出 = 模型未生效，该"分析"无效，不得作为证据。

可用 `llvm-mca -mtriple=riscv64-unknown-linux-gnu --mcpu=help` 列出本机 llvm-mca 支持的全部 CPU；上表为 LLVM 公版自带模型的子集，以实际 `--mcpu=help` 输出为准。

### 4. 运行 llvm-mca 与瓶颈分析

```bash
# 快速分析（-mtriple 与工程产物一致；-mattr 与工程 -march 启用的扩展对齐，含 +zvbb/+zvbc 时逐一列出）
llvm-mca -mtriple=riscv64-unknown-linux-gnu -mcpu=<cpu> -mattr=+v --all-stats --iterations=100 < hot.s
# 深度分析
llvm-mca -mtriple=riscv64-unknown-linux-gnu -mcpu=<cpu> -mattr=+v --bottleneck-analysis --all-views --timeline < hot.s
```

关键指标：**IPC**（越高越好，上限=发射宽度）、**Block RThroughput**（单迭代吞吐周期下限，越低越好）、**Resource Pressure**（端口占用，无单端口过载为优）、**Timeline**（指令级并行度）。

瓶颈诊断优先级：数据依赖链（RAW/WAW/WAR 关键路径）→ 执行单元竞争（LSU 饱和、VALU 竞争）→ 向量寄存器压力（溢出）→ `vsetvli` 开销。完整解读与常见优化方向见 `references/mca_guide.md`。

> **llvm-mca 能力边界（防伪证据）**：llvm-mca 是静态吞吐模拟，**不建模**分支预测、cache/TLB 行为、访存延迟——结论中不得出现"分支预测失败代价 N cycles""cache miss 影响"类静态分析推断。这些属于真机 L3（perf）范畴，本技能不展开。

### 5. 优化实施与回归（主 Agent 职责）

- **按批回归**：每轮收集全部已实施优化，一次构建 + 一次运行覆盖所有被改条目的测试，不逐热点重验；批内某条目回归失败仅回退该条目。
- **双重回归**：正确性回归（同一组测试、输出一致）+ **L2 指令数回归**（防止 mca 局部改善但整体指令数上升）。"整体"的可执行口径见 `references/perf_measure.md` 3.3 节（逐热点 `instret_per_elem` 对比 + 批汇总，上升即回退对应条目）。
- **A/B 择优**：多候选方案（intrinsic vs asm、不同 LMUL、软件流水）按 `references/perf_measure.md` 判据统一度量：winner = L2 指令数最低者；并列（<5%）取 L1 IPC 高者；再并列取 intrinsic 版（可维护性优先）。非 winner 版本记入 `ab_variants`（`rejected_reason` 必填）。
- **优化终止条件**（三条件同时满足）：IPC ≥ Dispatch Width × 0.7（**Dispatch Width 取本次分析实测输出**，见第 3 节表）、连续两轮 Block RThroughput 差距 < 5%、输出 `No resource or data dependency bottlenecks`。
- **收敛兜底（必须，防止永不终止）**：三终止条件是"接近模型绝对最优"判据，访存密集代码、顺序核目标、依赖链天然过长的热点可能**永远达不到**——此时按兜底退出，不算失败：
  1. **轮次上限**：每热点最多迭代 **5 轮**；或
  2. **收益收敛**：连续 2 轮 L2 `instret_per_elem` 改善 < 1%。
  兜底退出时 `conclusion` 写明"收益收敛，未达模型最优（IPC=X，Dispatch Width=Y）"，`perf` 照常落盘——静态模型的最优不是真机最优，兜底退出的结果同样是有效产出。

### 6. 结果记录（`perf` 字段 schema）

```jsonc
"perf": {
  "baseline_kind": "scalar_c",
  "metrics": {
    "instret_per_elem_baseline": 12.4,
    "instret_per_elem_variant": 3.1,
    "block_rthroughput_baseline": 9.0,
    "block_rthroughput_variant": 4.0,
    "ipc_variant": 4.8,
    "mcpu": "sifive-p870"
  },
  "env": "qemu-tcg-vlen256",
  "ab_variants": [
    { "kind": "asm",       "instret_per_elem": 2.9, "ipc": 5.1, "winner": true },
    { "kind": "intrinsic", "instret_per_elem": 3.1, "ipc": 4.8, "winner": false,
      "rejected_reason": "instret 差距 6.45% > 5% 并列阈值，L2 最低者（asm）直接胜出，可维护性 tie-break 未触发" }
  ]
}
```

独立模式写入 `<project_root>/optimize_result.json`（条目结构见下方 §6.1 schema）；衔接 riscv-scan 产物时写对应条目的 `perf` 字段（`marking` 追加 `性能：<一句话>（perf 字段见详情）`，见「输入与前置条件」的跨技能写入权说明）。L2 计数读取用 `resources/perf_cnt.h`（`perf_median5` 同进程 A/B）或 QEMU TCG plugin（先探测可用性，见 perf_measure.md 3.2）。

### 6.1 `optimize_result.json` 条目 schema（独立模式）

顶层对象含 `schemaVersion: "1"`（本 schema 版本号，演进时递增；`perf` 字段回写 scan_result.json 时同样携带 `"perf_version": 1` 标记）：

```jsonc
{
  "schemaVersion": "1",
  "hotspots": [
    {
      "hotspot": "sumsq",                    // 必填，函数名或「file:L1-L2」区间标识
      "files": ["src/vec.c"],                // 必填，该热点涉及的源文件
      "tier": "hot",                         // 必填，hot/warm/cold；独立模式用户未指定时**默认 warm**（判定参考：内层循环每次输入元素均执行 → hot；仅分支命中时执行 → warm/cold，可结合调用频率）
      "metrics": { /* 与 perf.metrics 同构 */ },
      "ab_variants": [ /* 与 perf.ab_variants 同构 */ ],
      "conclusion": "一句话结论",             // 必填
      "env": "qemu-tcg-vlen256",             // 必填，L2 度量环境（合法取值见 perf_measure.md §3.4）
      "regression": {                        // 必填，最近一轮回归结论
        "correctness": "PASS",               // PASS/FAIL
        "l2_regress": "PASS"                 // PASS/FAIL/NOT_RUN（未做 L2 时须解释）
      }
    }
  ]
}
```

## 主 Agent 职责

- 枚举热点、构造任务包（热点范围 / `-mcpu` / 编译参数 / 临时产物目录）、分派与回收分析结果。
- **唯一结果提交者**：所有 `perf`/结论写入由主 Agent 在回归验证后统一执行；**唯一实施者**：源码修改由主 Agent 统一实施（Analyzer 只读）。
- 按批执行回归；实施时确保一次只改一组互不冲突的热点文件。
- 汇报：处理了哪些热点、改了哪些文件、mca 前后对比要点、回归测试结论。

## 分析 Subagent 约束（agents/riscv-asm-analyzer.md）

- 绑定唯一热点；互不依赖的热点可并行（建议并发 ≤ 4，控制 llvm-mca CPU/内存占用）。
- **只读分析**：不修改源码；只返回结构化分析（基线指标 / 瓶颈 / 建议 / `suggested_conclusion`），优化由主 Agent 汇总择优后统一实施。
- 不直接写结果记录；不直接向用户提问（缺信息返回 `BLOCKED`）。
- 证据必须可验证：所有性能指标附 llvm-mca 原始输出或关键摘要。
- **调用格式（pi ≥ 1.10，必须严格遵守）**：`subagent` 工具不接受顶层 `workflow` 字段——并行派发直接传 `args.tasks` 数组：

```
subagent({ args: { tasks: [
  { agent: "riscv-asm-analyzer", task: "<热点1分析指令>", cwd: "<work/tasks/hot1>", label: "analyze <hot1>" },
  { agent: "riscv-asm-analyzer", task: "<热点2分析指令>", cwd: "<work/tasks/hot2>", label: "analyze <hot2>" }
] } })
```

禁止形态：`subagent({ workflow: "parallel", ... })`（顶层 `workflow` 字段会被工具拒绝并报 "unsupported fields"，子代理不会被启动）。

## 目录结构

```
riscv-optimize/
├── SKILL.md                        # 本文件：流程、-mcpu 表、度量体系、结果 schema
├── .gitignore                      # 排除运行时下载产物（resources/llvm-mca/ 等）
├── references/
│   ├── mca_guide.md                # llvm-mca 输出解读、瓶颈判读、常见优化方向、GCC 管线清洗细则
│   └── perf_measure.md             # 三级度量口径、核心禁令、L2 做法、A/B 择优判据
├── agents/
│   └── riscv-asm-analyzer.md       # 热点级分析 Subagent（输入协议、返回协议；只读）
├── scripts/
│   └── clean_asm_for_mca.sh        # GCC -S 输出清洗为 LLVM MC 可解析指令流
├── tests/
│   └── run_test.sh                 # 脚本回归测试（清洗/安装 env 生成/perf_cnt.h 双架构编译）
└── resources/
    ├── llvm_mca_env.sh             # llvm-mca 幂等安装（LLVM ≥ 22；主 Agent 调用，flock 防并发）
    ├── perf_cnt.h                  # rdcycle/rdinstret 计数辅助（perf_median5 / perf_report）
    ├── env.sh                      # 运行时生成（llvm_mca_env.sh 产物），不入库
    └── env.d/                      # 运行时生成，不入库（llvm-mca/ 同）
```

脚本与文档内路径一律相对技能根（脚本用 `SKILL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"` 自解析；文档用 `<skill_root>` 占位）。`.gitignore` 已排除 `resources/llvm-mca/`、`resources/env.d/`、`resources/env.sh` 等运行时下载产物。

## 与其他技能的衔接

- **riscv-scan / riscv-migrate / riscv-verify**（同仓库）：迁移完成且功能验证通过后，用本技能做性能优化。`tier`/`perf` 字段按「输入与前置条件」的说明读取/回写（协议文档补齐前以本技能约定为准，不声明 schema 兼容）。**待协议侧补充的两件事**（应向 riscv-scan 协议维护方提出）：① `tier`/`perf` 字段纳入 `project_scan.md` schema；② `marking` 解析规则声明"非语汇表前缀（如 `性能：`）应忽略"，使性能追加不破坏下游状态机。
- **衔接实操**（衔接模式一个完整往返）：
  1. 读 `scan_result.json`，筛 `status=DONE` 条目，按 `tier`（缺省 warm）+ 既有 `perf` 有无排序取热点清单；
  2. 对每热点：用条目 `file_path`+`start_line`/`end_line` 定位源码，按第 1 节提取 `hot.s`；
  3. 分析/实施/回归走本技能主流程（§1–§5）；
  4. 回写：条目 `perf` 按第 6 节 schema 落盘（含 `perf_version`），`marking` 按「跨技能写入权」规则追加。
- **独立使用**：任何已能编译运行的 RISC-V 代码（含 RVV），指定热点与编译参数即可分析优化，无需 scan_result.json。

## 边界

- 只做静态吞吐分析 + 动态指令数度量 + 代码级优化；不做 wall-clock 基准测试报告、不做跨架构性能对比。
- 正确性验证归迁移/验证技能或用户自己的测试；本技能的回归只是"优化不破坏语义"的守门。
- `perf_cnt.h` 在 QEMU 下的绝对数值仅限同进程 A/B 相对比较（口径见 references/perf_measure.md 3.0 节）。
