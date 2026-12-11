# 扫描结果增强细则（enhance_scan）

本文对应 `riscv-enhance-scan` 技能三段（审核 / 补充 / 完善）的实施细则。输入为 kb-scanner（schemaVersion 2.0）的 `scan-result.json`；schema、词表、跨字段规则的**唯一权威**是本技能 `references/protocol/` 冻结副本（来源：RvPort 仓库 `tools/kb-scanner/schemas/`，协议演进以仓库为准）。

## 协议语义基线（审核前必读）

1. **`conclusion` 不等于证据**：`severity` / `actionable` / `blocking` / `findingType` 是扫描器的静态判断，AI 审核的任务正是复核其合理性——判断必须回看 `fact`、`occurrences[]`、`evidenceChain`（`steps[]` / `edges[]` / `breaks[]`）的原始证据，禁止只读 conclusion 就下 verdict。
2. **完整性五态**：`complete`（主路径全通、无 break）/ `inactive`（x86 路径未被目标配置选择）/ `partial`（证据不全）/ `ambiguous`（多候选无法唯一选择）/ `unknown`（静态分析无法形成结论）。`partial`/`ambiguous`/`unknown` 必须至少一个 `break`。
3. **代码上下文预算**：命中行前后各 20 行、每位置硬上限 256 行 / 65536 字符；更大范围属于平台侧 code-context 接口，**协议内不伪造**。
4. **静态边界**：`staticAnalysisOnly=true`、`compiled=false`、`linked=false`、`testsExecuted=false` 是常量。OS/内核/系统调用/驱动/板级迁移不在协议范围内。
5. **封闭扩展**：核心对象字段封闭；扩展键必须匹配 `org.rvport.kb-scanner.<capability>` 命名空间。本技能审核扩展键冻结为 `org.rvport.kb-scanner.enhance-review`。

## 一、审核段（audit）

### 1.1 审核单元与顺序

- 审核单元 = 一条 finding（按 `id` 定位；不要按 occurrence 数拆分——occurrence 数不参与计数，`countUnit` 固定 `finding`）。
- 顺序按 `vocabulary.stableOrdering.findings = ["id"]`；分块给审核 worker 时按此顺序切片，保证多 worker 结果可拼。

### 1.2 审核动作（每条 finding）

1. 读 `fact`：kind（9 枚举之一）、matchedText、primaryLocation（span + context.lines + highlights）、symbol；
2. 读 `conclusion`：这是**被审对象**，不是输入事实；
3. 回看 `occurrences[]`：每个命中位置的 selectionStatus（selected / inactive / not_selected / unknown）与 status——**特别注意 `inactive`/`not_selected` 命中**：conclusion 若对全量位置断言 severity，而证据显示命中的都是未选中分支，即为误报候选；
4. 回看 `evidenceChain`：primaryPath 是否连通、breaks 是否与 status 一致、knowledge 旁支（matches_knowledge）实际引用了什么。

### 1.3 verdict 判据

| verdict | 判据（满足全部） | 典型场景 |
| ------- | ---------------- | -------- |
| `not_needed` | 证据行可独立复核得出「不需要迁移」；给出原因归类（见 1.4）；主 Agent 抽查通过 | 死代码/注释内命中；`inactive`/`not_selected` 分支（目标配置不编译）；已有 RISC-V 守卫分支兜底（如 `#if defined(__riscv) && defined(__riscv_v_intrinsic)` 含 `#else`）；跨平台等价宏（字节序/对齐处理在 RV 语义等价）；test_asset 类且已被 riscv 工程同位覆盖；非架构绑定的普通 builtin |
| `needs_migration` | 证据确认真实迁移点；可在 verdict 里补充细化建议（仍守静态边界措辞） | 选中路径上的真实 intrinsic/asm/架构宏 |
| `uncertain` | 证据不足、evidenceChain 本身 partial/ambiguous/unknown 且 breaks 指向的缺口 AI 无法静态补全；或两次审核结论冲突 | 动态表达式（`dynamic_expression`）、预算截断（`context_budget_exceeded`）导致的证据缺口 |
| `scope_out` | 命中属于协议范围外（OS/内核/驱动/板级）；不判误报，注明「协议范围外」 | 扫描器误命中系统层代码 |

**置信度硬规则**：`not_needed` 必须引用 finding 内**已有的** evidence 行号/文本（fact.primaryLocation 或 occurrences[].location 的 span + 关键 context 行），主 Agent 抽查引用行能独立得出同一结论才采纳。凡需要编译/运行确认、或证据只覆盖部分 occurrence 的，一律 `uncertain`——**不得把"证据不足"改写为"已验证"（两个方向都不行：既不能洗成误报关闭，也不能洗成确认迁移）**。

### 1.4 not_needed 原因归类（verdict 必填 `reason_category`，冻结值）

`dead_code` / `inactive_branch` / `guarded_for_riscv` / `equivalent_semantics` / `non_arch_dependency` / `test_only`

> `scope_out` 是独立 verdict，**不在** reason_category 枚举内——"范围外"是裁决本身，不是"不需要迁移"的归因。verdict 非 `not_needed` 时 `reason_category` 一律 null/缺省（空字符串同样违规，校验器强制）。

### 1.5 verdict 写入格式（extensions，核心字段零改动）

```jsonc
// findings[i].extensions["org.rvport.kb-scanner.enhance-review"]
{
  "verdict": "not_needed",                      // not_needed | needs_migration | uncertain | scope_out
  "reason_category": "inactive_branch",          // 1.4 归类表冻结值；verdict 非 not_needed 时为 null/缺省（不接受空字符串）
  "evidence": [                                  // not_needed/needs_migration 必填 ≥1 条；uncertain/scope_out 可选，格式相同
    {
      "source": "occurrences[0].location",       // fact.primaryLocation | occurrences[i].location | evidenceChain.steps[i].source
      "lines": "120-124",
      "quote": "#ifdef __riscv ... #else",       // ≤3 行原文摘录
      "reading": "命中位于未被目标配置选择的分支"   // 一句话读法
    }
  ],
  "reviewed_by": "enhance-scan-worker-2",        // 产出该 verdict 的 worker / 或 "main-agent"
  "confidence": "high",                          // high | medium（uncertain 一律 medium 或不填）
  "note": ""                                     // 可选补充；措辞守静态边界
}
```

## 二、补充段（supplement）

### 2.1 扫描维度（kb-scanner 静态规则覆盖不到的语义级信号）

| 维度 | 找什么 | 典型特征 |
| ---- | ------ | ------- |
| `x86_register_constraint_asm` | x86 寄存器约束 / 指令助记符内联汇编 | `__asm__ __volatile__` 含 `"=a"`/`"b"`/`"c"`/`"D"`/`"S"` 约束、`cpuid`、`rdtsc`、`bswap`、`lock` 前缀 |
| `arch_probe_semantics` | CPU 特性探测的**语义用法** | `cpuid` 结果分支、`__builtin_cpu_supports`、getauxval(AT_HWCAP*) 驱动的函数选择 |
| `simd_header_include` | 架构专有头（kb-scanner 只报 intrinsic 调用时可能漏裸 include） | `<immintrin.h>` `<x86intrin.h>` `<arm_neon.h>` `<arm_sve.h>` include 但文件内无直接 intrinsic 调用 |
| `tso_dependency` | 依赖 x86 TSO 隐式内存序的无锁代码 | 双检查锁、Dekker/Peterson、store-load 依赖、relaxed 原子「顺带」依赖强序 |
| `unaligned_assumption` | 非对齐访问假设 | 直接对 `uint32_t*` 强转未对齐缓冲解引用（RV 上需 Zicclsm 或改打包访问） |
| `arch_suffix_dlopen` | 架构后缀动态库加载 | `dlopen("libfoo_x86_64.so")` / `libfoo_avx2` 等运行时架构选择 |
| `missing_arch_variant` | 缺失架构变体目录/文件 | 存在 `*_x86_64`/`*_amd64`/`*_arm64`/`*_aarch64` 而无 `*_riscv64`/`*_rv64` 兄弟。**落点约束**：v2 finding 的位置必须指向真实存在的 source span，缺失文件本身没有位置——finding 的 `fact.primaryLocation` 落在**引用该变体的位置**（如 Makefile/CMake 中选择 `*_x86_64` 的规则行、构建脚本中的架构分支），`conclusion.reason` 写明缺失的是哪个兄弟路径；找不到任何引用位置时该发现降级为 diagnostics（`enhance.suspected-missing-variant`），不构造 finding |

### 2.2 候选核实（防误报，每条新 finding 前必做）

1. 读命中处上下文（遵守只读；不伪造协议级 context——AI 侧读文件不受协议预算约束，但引用进 finding 的 context 遵守预算）；
2. 确认非注释、非死代码、非 `__riscv` 合格守卫内代码；
3. 对照既有 findings 去重：**键 = `fact.kind` + `fact.primaryLocation`（file+span）+ `matchedText`**；与既有 finding 重叠时**不构造新 finding**，报给主 Agent 并入既有 finding 的 `org.rvport.kb-scanner.enhance-merge` 扩展（格式见 2.3b），不重复入册。

### 2.3 新 finding 构造（v2 合规）

- 顶层结构完整：`id` / `fact` / `conclusion` / `occurrences[]` / `primaryOccurrenceId` / `evidenceChain`；
- `id`：稳定可复现（规范化项目相对路径 + 语义身份 + producer `riscv-enhance-scan` + 内容事实；禁含绝对路径/时间/随机数/地址/遍历序），模式如 `enh-intrinsic-<relpath 带连字符>-L<line>-<symbol>`。**协议 id 字符集 `^[A-Za-z0-9][A-Za-z0-9._:-]*$`**（正则形式上允许冒号，但 `/` 非法、路径须摊平；本技能约定分隔符一律用 `-`，如 `enh-arch_probe-src-cpu.c-L17-cpuid_vendor`）；
- `fact.kind`：从 9 枚举中选**最贴近**的——语义信号多落在 `architecture_probe` / `header_include` / `vector_type` / `test_asset`；`missing_arch_variant` 落在**引用缺失变体的构建规则位置**（kind 用 `build_argument`，见 2.1 落点约束）；拿不准时用 `architecture_probe` 并在 conclusion.reason 说明；
- `source` 结构：项目相对路径（禁绝对路径/`..`/反斜杠）、span 一基 end-exclusive、context 带真实行号与 highlights（预算 ≤256 行/65536 字符，超限截断并 `truncated=true` + `reasonCodes=[context_budget_exceeded]`）；
- `conclusion`：**双语必填**（`suggestion` 中文 + `suggestion_en` 英文，同时非空、确定程度一致）；`status` 诚实评估——AI 补充的证据通常只覆盖局部，**多数情况应为 `partial`（带 break，reasonCode 如 `missing_reference`）而非 `complete`**；`confidence` 如实；
- `evidenceChain`：primaryPath 含命中锚点、按真实 edge 连通；`steps[]` 全部为 code step（带各自 source）；无 break 的 `complete` 仅在证据确实完整局部链路时使用；
- 静态边界措辞：建议文本不宣称"已编译/已测试"；不出现 ready-like 断言。

### 2.3b merge_candidate 扩展（重叠发现并入既有 finding）

新候选与既有 finding 去重键重叠时，**不新增 finding**，把新发现并入既有 finding 的扩展（键冻结 `org.rvport.kb-scanner.enhance-merge`），结构：

```jsonc
// findings[i].extensions["org.rvport.kb-scanner.enhance-merge"]（既有 finding 上追加/合并）
{
  "merged_candidate_ids": ["enh-tso-src-lock.c-L55-dcheck"],  // 被并入的新候选 id（≥1）
  "summary": "occurrence 补充：src/lock.c L55 存在同型双检查锁",  // 新发现一句话摘要
  "merged_by": "enhance-scan-worker-3"                        // 执行并入的 worker / main-agent
}
```

- 该扩展只允许出现在**既有 finding**（输入中已存在）上；校验器校验三字段非空与 merged_candidate_ids 非空数组；
- 既有 finding 已有 `enhance-review` 扩展时二者并存（互不影响）；
- 被并入候选的完整 finding 对象不落盘——如需保留全文，放入 worker 返回结果由会话记录承载，不写进产物文件。

### 2.4 summary 重算（确定性规则，写回前执行）

| 字段 | 规则 |
| ---- | ---- |
| `findings` | enhanced 文件 findings 数组实际长度 |
| `files` | 沿用原值（AI 不重新统计 analyzed 文件数） |
| `blocking` | `conclusion.blocking == true` 计数 |
| `hints` | `findingType` 含 `hint`（不区分大小写）计数 |
| `issues` | `findings - hints` |
| `inactiveOrGuarded` | `archReachability ∈ {inactive, not_selected}` 计数 |
| `portabilityGaps` / `referenceSources` / `references` | 沿用原值（本技能不引入新引用源） |
| `countUnit` | 恒 `finding` |
| `readiness` | **沿用原值，永不改动**（升与降都不行——降级同样属于结论改写，交给下游迁移流程判定） |
| `status` / `reasonCodes` | summary 与 project 的沿用原值（审计语义不变） |
| `project` 对象 / `scan` 对象（非 extensions 部分） | 整体原值保留（校验器比对） |

## 三、完善段（refine）

质量问题**不直接改原 finding**（核心字段封闭），一律追加 `diagnostics[]`：

| 质量问题 | diagnostic 记录要点 |
| -------- | ------------------- |
| span 漂移（context 行文本与 highlights 对不上实际代码） | code=`enhance.span-drift`，representativeLocation=该位置，findingIds 关联 |
| context 违规（越界高亮、伪造列号、超预算未标 truncated） | code=`enhance.context-violation` |
| 协议违规（complete 却带 breaks、primaryPath 不连通、五态缺 break） | code=`enhance.chain-violation` |
| 可疑重复（两个 finding 主位置/文本高度重合） | code=`enhance.suspected-duplicate` |
| 疑似缺失架构变体但找不到引用位置（2.1 落点约束不满足，无法构造 finding） | code=`enhance.suspected-missing-variant`，refs 指向变体兄弟位置 |

- `diagnostic` 必填：`id`（`enh-diag-<序号>`，稳定）、`code`、`stage`（`enhance-refine`）、`severity`、`status`（一般 `complete`——质量问题本身证据完整；不确定用 `partial` + break 语义的 reasonCodes）、`reasonCodes`、`count`（≥1）、`findingIds`、`refs`；
- 双语合同对 diagnostic **不适用**（只约束 finding 的 conclusion）；
- 新增 diagnostics 会改变 `diagnostics[]` 长度——schema 无 diagnostics 计数字段，无需同步计数。

## 合成与校验（主 Agent）

1. 合成顺序：原 JSON 深拷贝 → 逐 finding 写 extensions（审核写 `enhance-review`，重叠并入写 `enhance-merge`，见 2.3b）→ 追加新 findings（**按 id 字典序归位**，满足 stable-order）→ 追加 diagnostics → 按 2.4 重算 summary → 序列化（保持 2 空格缩进）；
2. 校验链（两步都过才算完成）：
   ```bash
   # 第一步：输入预检（入口前置条件，不施加增强层规则）
   python3 ${RISCV_SKILLS_ROOT}/riscv-enhance-scan/scripts/validate_enhanced_result.py \
     --input-only <输入>/scan-result.json
   # 第二步：输出终检（schema + 规则 + 增强层 + 沿用字段 + 核心字段不动）
   python3 ${RISCV_SKILLS_ROOT}/riscv-enhance-scan/scripts/validate_enhanced_result.py \
     --original <输入>/scan-result.json --expect-enhanced <输出>/scan-result-enhanced.json
   ```

## 协议冻结副本与权威源

- **运行时权威** = 本技能 `references/protocol/` 三件套（schema / vocabulary / reference-rules）：校验器与 worker 一律以此为准，技能目录自包含、不依赖仓库根目录。
- **来源** = RvPort 仓库 `tools/kb-scanner/schemas/`；协议演进以仓库为准。更新流程：从仓库拉新版本 → **整体替换**本目录三件（禁止单文件局部改）→ 跑 `tests/run_test.sh` 全量回归（fixture 若因协议演进失效，按新协议修 fixture 而非放宽校验器）。
- 仓库根 `技能参考-扫描结果协议/`（含设计文档 schema-v2-design）是**参考阅读包**，不是运行时依赖；两者内容漂移时以 RvPort 仓库为准更新两处副本，技能内副本永远与最近一次回归通过的版本一致。
   校验内容：v2 schema（draft 2020-12）→ reference rules 全表 → 增强附加规则（双语非空、extensions 命名空间、verdict 枚举、核心字段与 original 指纹一致、summary 重算一致）。
