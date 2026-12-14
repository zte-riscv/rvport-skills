# 性能度量体系（perf_measure）

本文定义 `riscv-optimize` 技能的**性能度量口径**。快速门禁、深度迭代与 A/B 择优**必须**采用本文口径。

## 0. 核心禁令（先记住）

- **禁止用 QEMU user-mode 的 wall-clock 时间作为性能证据**。QEMU TCG 的运行时间由翻译开销主导，与目标微架构无关；"在 QEMU 里跑 5 次取中位数、相对 x86 ±5%" 这类跨架构 wall-clock 对比**没有物理意义**。
- **禁止用跨架构（x86 原生 vs RV/QEMU）的任何运行时间比值**宣称"性能持平/下降 N%"。
- 正确性验证（QEMU 逐字节 diff）不受本禁令影响——那是功能验证，不是性能度量。

## 1. 三级度量体系

| 级别 | 手段 | 环境 | 决定性 | 用途 |
| ---- | ---- | ---- | ------ | ---- |
| **L1 静态** | `llvm-mca`（IPC / Block RThroughput / Resource Pressure） | 开发机 | 是 | 快速门禁（必做）、深度迭代、A/B 择优判据 |
| **L2 动态指令数** | A/B 同环境对比：QEMU TCG insn plugin（权威）或 `rdinstret` 差分，统计**每输入元素动态指令数** | QEMU 或真机 | 是（同环境 A/B 内） | 热点排序、RVV 版 vs 标量版整体收益确认 |
| **L3 真机周期** | `rdcycle` 差分（中位数），或 perf | 真机（如有） | 补充 | 最终验收参考；无真机时省略并标注 |

**优先级**：L1 必做且决定门禁；L2 用于确认"整体确实省指令"（防止 mca 局部好看但整体退化）；L3 有真机才做。QEMU 下的 `rdcycle` 数值仅可用于**同一 QEMU 进程内的 A/B 相对比较**，且须标注 `TCG 环境，仅供参考`。

## 2. "性能持平"的重定义

性能表述一律为**同目标基线对比**，不做跨架构比较：

- **基线（baseline）**：同一热点函数的**标量 C 实现**（原逻辑直译版，在 RV 上编译运行），或优化前的等价实现。
- **对比版（variant）**：RVV intrinsic / 手写汇编 / 优化后实现。

判定规则（按顺序）：

1. L1：variant 的 Block RThroughput（每迭代周期下限）**低于** baseline 的标量循环 → 静态占优；
2. L2：variant 的 `instret / 输入元素数` **低于** baseline → 动态占优；
3. 两项均占优且 L2 差距 ≥ 10% → 结论写"相对同目标标量基线：指令数 -N%，静态 Block RThroughput -M%（<cpu>）"（**≥10% 是结论措辞的"显著"门槛**，用于对外表述；不是择优判据）；
4. 两项均占优但 L2 差距 < 10% → 写"指令数 -N%（未达显著阈值）"，不加"显著"措辞；
5. 任一不占优 → 写明劣势项与原因，列为下轮优化对象。

> **阈值关系说明**：§5 A/B 择优的并列阈值 <5% 与本节 ≥10% 是两回事——前者判定两个 variant 是否算"并列"（决定 tie-break 走向），后者判定结论能否用"显著"措辞。不要混用。

## 3. L2 具体做法

### 3.0 L2 权威来源优先级（先读这条）

1. **QEMU TCG insn plugin（`libinsn.so`）为权威来源**——它统计的是真实执行的 guest 指令数，不受翻译缓存/调度噪声影响；
2. `rdinstret` 差分（`resources/perf_cnt.h`）**仅作同进程 A/B 的快速校验**：QEMU user-mode 下 `rdinstret` 含翻译开销噪声，跨进程波动可达 2 倍以上，绝对值不可比；A/B 两个版本必须**在同一进程内先后执行** `perf_median5` 再取比值；
3. 两者分歧时以 plugin 为准，并在结论标注分歧幅度。

### 3.1 计数读取（`resources/perf_cnt.h`）

对比测试包含 `<skill_root>/resources/perf_cnt.h`。推荐用 `perf_median5`（kernel 为 `void(*)(void)`；带参 kernel 经 setup 回调/全局变量传参），它自带 5 次独立中位数（instret 与 cycle 分别取中位）：

```c
#include "perf_cnt.h"

static void kernel_rvv(void) { ... }       /* 被测版本，参数经全局变量传入 */
static void kernel_scalar(void) { ... }    /* 标量基线，同一进程内先/后执行 */

uint64_t s_ins, s_cyc, v_ins, v_cyc;
perf_median5(kernel_scalar, reset_input, &s_ins, &s_cyc);
perf_median5(kernel_rvv,   reset_input, &v_ins, &v_cyc);
perf_report("scalar", s_ins, s_cyc, n);   /* 输出 JSON 行 */
perf_report("rvv",    v_ins, v_cyc, n);
```

也可用 `perf_instret()` / `perf_cycle()` 手工差分计时（同进程内成对使用）。

注意事项：

- 计时区只包核心 kernel，排除初始化/IO；每次迭代重新构造或还原输入，防止编译器删除工作（可用 `PERF_DNO(p)` 消费结果）。
- **A/B 两版本必须在同一 QEMU 实例（同一次运行）内差分**——跨进程的 `rdinstret` 绝对值不可比（见 3.0）。
- **真机注意**：Linux 用户态读 `cycle/instret` 依赖内核配置，读出恒 0 时改用 L1 + QEMU plugin。
- 参考侧（x86/ARM）不需要计数——L2 只做 RV 内部 A/B，不做跨架构数字。

### 3.2 QEMU TCG insn plugin（L2 权威实现）

**先探测后使用**（部署的 QEMU 静态包不一定带 plugin）：

```bash
# 探测：找得到 plugin 且能跑通才算可用
PLUGIN_PATH="$(find "$(qemu-riscv64 -plugin help 2>&1 | head -1 >/dev/null 2>&1 && echo /usr/lib/qemu /usr/local/lib/qemu /usr/local/share/qemu 2>/dev/null)" -name 'libinsn.so' 2>/dev/null | head -1)"
qemu-riscv64 -cpu max,vlen=256 -plugin "${PLUGIN_PATH:-libinsn.so}" -d plugin ./bench.elf
```

探测失败（命令报 `-plugin` 不支持或找不到 `libinsn.so`）→ **显式记录退回决策**：结论 `env` 字段写 `rdinstret-diff（plugin 不可用）`，不得静默退回。按线程输出动态指令数，是 L2 的权威来源。plugin 不可用时退回 3.1 的 `rdinstret` 差分（两者同为"动态指令数"口径）。VLEN 与 `-mcpu` 选定的目标一致（如目标 VLEN=256 就写 `vlen=256`；`-cpu max` 默认 VLEN=128，须显式覆盖）。

### 3.3 L2 回归口径（"整体指令数"的定义）

SKILL 要求每轮优化后做"L2 指令数回归（防止局部改善但整体退化）"，**"整体"的可执行定义**：

- **范围** = 本轮批内全部被改热点的对应 benchmark 程序（每热点一个 A/B 计数程序，同进程内标量基线 vs 优化后版本）；
- **指标** = 各热点 `instret_per_elem` 逐项对比 + 汇总（Σ instret_variant 相对 Σ instret_baseline 的变化）；
- **通过条件** = 每个被改热点的 `instret_per_elem` 不高于优化前记录值（允许噪声内波动 <1%），且批汇总无上升；
- **归因** = 某热点指标上升 → 定位到该热点的本轮改动，回退该条目（与按批回归的回退粒度一致）；
- 汇总口径写入 `perf.env` 字段（取值见 §3.4）。

### 3.4 `env` 字段枚举表（权威）

| 取值 | 含义 |
| ---- | ---- |
| `qemu-tcg-vlen<V>` | QEMU TCG insn plugin 度量（L2 权威），`<V>` 为目标 VLEN（如 `qemu-tcg-vlen256`） |
| `rdinstret-diff（plugin 不可用）` | plugin 探测失败退回 rdinstret 同进程差分（须标注，见 3.2） |
| `real-hw-perf:<型号>` | 真机 perf（L3 补充时附加） |
| `real-hw-<型号>` | 真机 rdcycle 差分（L3 补充时附加） |

此表是 `env` 字段的唯一合法取值来源；SKILL.md 与其他文档中的示例一律引用本表，不得另造写法。

## 4. 结构化 `perf` 字段

性能数据写入结果记录（独立模式 `optimize_result.json`；衔接 riscv-scan 产物时写条目 `perf` 字段），结论字段只放一句话 + 指向 `perf`：

```jsonc
"perf": {
  "perf_version": 1,                    // perf 结构版本（schema 演进时递增）
  "baseline_kind": "scalar_c",          // 见下方 baseline_kind 选择规则
  "metrics": {
    "instret_per_elem_baseline": 12.4,
    "instret_per_elem_variant": 3.1,
    "block_rthroughput_baseline": 9.0,  // llvm-mca
    "block_rthroughput_variant": 4.0,
    "ipc_variant": 4.8,
    "mcpu": "sifive-p870"
  },
  "env": "qemu-tcg-vlen256",            // 见 §3.4 env 枚举表
  "ab_variants": [                      // A/B 择优时多个版本，winner 落盘
    { "kind": "asm",       "instret_per_elem": 2.9, "ipc": 5.1, "winner": true },
    { "kind": "intrinsic", "instret_per_elem": 3.1, "ipc": 4.8, "winner": false,
      "rejected_reason": "instret 差距 6.45% > 5% 并列阈值，L2 最低者（asm）直接胜出" }
  ]
}
```

**`baseline_kind` 选择规则**：`scalar_c`（首轮——variant 对比同热点的标量 C 直译版）｜`prev_impl`（第 2 轮起——对比上一版优化实现）。即：整个优化会话的首轮基线恒为 `scalar_c`，之后每轮基线是上一轮产物，用 `prev_impl`。

**`ab_variants` 条目字段**（与 `metrics` 的字段名保持一致口径）：`kind`（intrinsic/asm/lmul-<m>/swpipe 等方案标签）、`instret_per_elem`（数字）、`ipc`（数字）、`block_rthroughput`（数字，可选但给出时与 metrics 同名同义）、`winner`（bool）、`rejected_reason`（非 winner 必填）。

## 5. 择优判据（A/B 择优）

1. 默认只产出 **intrinsic 版**（热点条目额外产出 asm 版或备选 LMUL 方案）；
2. 统一用 L1 + L2 度量所有版本；
3. **winner = L2 指令数最低者**；L2 并列（差距 <5%）时取 L1 IPC 高者；再并列取 intrinsic 版（可维护性优先）；
4. 非 winner 版本不删除记录，写入 `ab_variants`，`rejected_reason` 必填——这是后续再优化的起点。

## 6. 流程衔接

| 阶段 | 度量动作 |
| ---- | -------- |
| 快速门禁 | L1 单点 llvm-mca：向量版 Block RThroughput 相对同长度标量基线无优势、单一端口压力 >90% 且有已知可消除原因（如循环内冗余 `vsetvli`）、向量寄存器溢出——满足其一即 **`OPTIMIZE_REFLOW`**（回流重写） |
| 深度迭代 | L1 多轮（`--bottleneck-analysis --all-views`）+ 每轮 L2 回归；终止条件见 [mca_guide.md](mca_guide.md) 第 7 节 |
| A/B 择优 | 第 5 节判据；全部版本记入 `ab_variants` |

**`OPTIMIZE_REFLOW` 回流路径**（本技能内部令牌，语义对齐 v1 协议回流风格）：

| 触发位置 | 回流位置 | 动作 |
| -------- | -------- | ---- |
| 快速门禁（L1 单点无优势/端口过载/寄存器溢出） | 原 Analyzer（同一热点重开一轮） | 附门禁失败原因重新分析；连续 2 轮门禁不过 → 主 Agent 判定放弃该热点的向量方案，保留标量实现并写入 marking |
| L2 回归（某热点 instret_per_elem 上升） | 主 Agent 回退该条目改动 | 记录回退原因进 `ab_variants[].rejected_reason`；其余条目不受影响 |
