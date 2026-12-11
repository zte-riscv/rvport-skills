---
name: riscv-enhance-scan
description: RISC-V 迁移可选增强步（1.5）：对 kb-scanner（schemaVersion 2.0）产出的 scan-result.json 做 AI 审核、补充、完善。审核=复核每条 finding 的 conclusion 合理性（必须回看 fact/occurrences/evidenceChain 原始证据），确认不需要迁移的 finding 给出裁决与可核验说明（verdict=not_needed + 证据引用），证据不足保持存疑、禁止洗白为已验证；补充=扫描静态扫描器遗漏的迁移点，产出 v2 合规新 finding（双语 suggestion 必填）；完善=行号漂移、证据链违规等问题以 diagnostics 结构化记录。输入 scan-result.json 只读，输出 scan-result-enhanced.json（原 finding 核心字段不动，审核结论写 extensions，计数重算、readiness 不升级）。只有主 Agent 可以写输出文件。
---

# RISC-V 扫描结果增强（riscv-enhance-scan）

> **架构：主 Agent 编排 + 阶段内动态 Subagent**

对平台侧知识库扫描器 **kb-scanner**（`schemaVersion 2.0`，协议见本技能 `references/protocol/` 冻结副本）产出的 `scan-result.json` 做三件事：**审核**（复核 finding 结论合理性，对不需要迁移的 finding 给出裁决与说明）、**补充**（找静态扫描器遗漏的迁移点，追加 v2 合规新 finding）、**完善**（以 diagnostics 结构化记录行号漂移、证据链违规等质量问题）。

本技能是**可选增强步**：输入是 kb-scanner 产物，不是 `riscv-scan` 的 v1 `scan_result.json`；两者协议独立，互不替代。

## 技能组总图（本技能 = 第 1.5 步，可选）

| # | 技能 | 职责 | 输入 / 输出 |
| - | ---- | ---- | ---------- |
| 1 | riscv-scan | v1 基础扫描，产出 scan_result.json | — |
| **1.5（本技能，可选）** | **riscv-enhance-scan** | **kb-scanner v2 结果的 AI 审核 + 补充 + 完善** | **输入：kb-scanner `scan-result.json`（只读）→ 输出：`scan-result-enhanced.json`** |
| 2 | riscv-migrate | 条目级迁移（2.x）+ 工程级验证（3.x） | 消费 v1 scan_result.json |
| 3 | riscv-verify | 迁移后功能验证（4.x） | 消费 v1 scan_result.json |

> 与 v1 三技能的关系：本技能消费与产出的都是 **kb-scanner v2 协议**（`references/protocol/` 下 schema + vocabulary + reference rules 冻结副本），与 v1 `scan_result.json` 跨技能协议（各技能内 `references/scan_result_protocol.md`）**互不通用**。若目标工程走 v1 migrate 流程，另行运行 riscv-scan；本技能的审核结论与新发现可作为人工对照参考。
>
> 主流程编排原则同技能组：**只有主 Agent 可以写输出文件**，Subagent 只读并返回结构化结果。

## 入口前置条件

- kb-scanner 产物目录中 `scan-result.json` 存在、`schemaVersion == "2.0"`、通过输入预检：`python3 ${RISCV_SKILLS_ROOT}/riscv-enhance-scan/scripts/validate_enhanced_result.py --input-only <产物目录>/scan-result.json`（只跑 schema + reference rules + 静态边界；**不用** `--expect-enhanced` 预检输入——kb-scanner 原始产物的 finding 可以没有 `suggestion_en`，双语合同只约束本技能新增 finding）。**不存在或不合法时：向用户说明并停止，本技能不代跑 kb-scanner**。
- 真实 kb-scanner 产出的生成方式（平台侧，参考）：
  ```bash
  python -m kb_scanner scan --input <项目目录> --rules rulesets/riscv-porting --output <输出目录> --format json
  ```
- 用户只要其中一段（只审核 / 只补充 / 只完善）时：按要求范围执行，摘要说明未覆盖段。

## 三段职责（细则见 [references/enhance_scan.md](references/enhance_scan.md)）

| 段 | 做什么 | 产出（写到哪里） |
| -- | ------ | ---------------- |
| **审核（audit）** | 逐 finding 复核 conclusion：回看 `fact`/`occurrences`/`evidenceChain` 原始证据独立判断。不需要迁移的 → `verdict=not_needed` + 证据行引用 + 原因归类；确认需迁移 → `needs_migration`；证据不足 → `uncertain`（**保持原判，禁止洗白**）；超协议范围（OS/内核/驱动/板级）→ `scope_out` | 每条 finding 的 `extensions["org.rvport.kb-scanner.enhance-review"]` |
| **补充（supplement）** | 按维度找 kb-scanner 静态规则覆盖不到的迁移点（x86 寄存器约束内联汇编、`cpuid`/`rdtsc` 探测、SIMD 专有头、TSO 依赖的无锁代码、架构后缀 dlopen、缺失架构变体等），候选逐条核实后构造 **v2 合规新 finding**（双语 suggestion 必填、证据链诚实、非 complete 态必须带 break） | `findings[]` 追加（原 finding 核心字段不动） |
| **完善（refine）** | 发现 span 漂移、context 越界/伪造高亮、`complete` 却带 breaks、primaryPath 不连通等**协议违规** → 以 `diagnostics[]` 追加结构化记录（含 findingIds 关联），**不直接改原 finding** | `diagnostics[]` 追加 |

## 协议遵从（硬规则，全部冻结值）

1. **只读输入**：`scan-result.json` 永不修改；增强结果写独立文件 `scan-result-enhanced.json`（默认与输入同目录，用户可指定路径）。
2. **原 finding 核心字段封闭不动**：审核结论只写入 finding 的 `extensions`（键名固定 `org.rvport.kb-scanner.enhance-review`，符合协议扩展命名空间）；任何情况下不新增/改删 finding 的核心字段。
3. **五态诚实**：新 finding 的 `conclusion.status` 诚实评估；`partial`/`ambiguous`/`unknown` 必须至少一个 `break`；**不得把证据不足改写为已验证**；空数组、零计数不表示"没有问题"。
4. **静态边界措辞**：所有建议文本不得宣称真实编译/链接/测试已执行；`readiness` **沿用原值、永不改动**（升与降都不行——降级同样属于结论改写，交给下游迁移流程判定；本技能不产出 ready）。
5. **双语建议合同**：本技能新增的每个 finding，`conclusion.suggestion`（中文）与 `conclusion.suggestion_en`（英文）**同时非空**，确定程度一致。
6. **ID 与排序**：新 finding 的 id 稳定（不含绝对路径/时间/随机数），集合按 vocabulary 冻结排序（findings 按 id 等）。
7. **计数重算（确定性规则）**：`summary.findings` = 总数；`blocking` = `conclusion.blocking==true` 计数；`inactiveOrGuarded` = `archReachability ∈ {inactive, not_selected}` 计数；`issues`/`hints` 按 `findingType` 是否含 `hint` 计数（沿用原文件词表）；`referenceSources`/`references`/`portabilityGaps` 沿用原值；`readiness` 及 summary/project 的 `status`/`reasonCodes` 原值保留；`project` 对象与 `scan` 对象（非 extensions 部分）整体原值保留。校验器对以上全部做一致性校验。

## 主流程

```text
读取 scan-result.json → validate_enhanced_result.py --input-only 预检 → 记录基线（finding id 清单 + 各 finding 核心字段指纹）
  → 分派审核 worker（按 finding id 分块，≤4 只读）
  → 分派补充 worker（按维度分派，≤4 只读；7 维度分 2 批：批A=x86_register_constraint_asm + arch_probe_semantics + simd_header_include，批B=tso_dependency + unaligned_assumption + arch_suffix_dlopen + missing_arch_variant）
  → 主 Agent 复核
      ├─ not_needed：抽查 evidence 引用行独立得出同结论 → 采纳；证据不足 → 降级 uncertain
      ├─ 新 finding：schema 校验 + 去重（键：fact.kind + fact.primaryLocation + matchedText 与既有 findings 比对；重叠 → merge_candidate 扩展）
      └─ 两次结论冲突 → 换 worker 复核一轮；仍冲突保守标 uncertain
  → 合成 scan-result-enhanced.json：
      原 findings 逐条加 extensions（核心字段不动；merge 场景加 enhance-merge 扩展）
      + 追加新 findings（双语 suggestion、诚实五态、按 id 字典序归位）
      + 追加 diagnostics（质量问题，关联 findingIds）
      + summary 按 §7 确定性规则重算（readiness 等沿用字段不动）
  → validate_enhanced_result.py --original <输入> --expect-enhanced <输出> 终检
  → 中文摘要（关闭 N 条 / 存疑 M 条 / 新增 K 条按 fact.kind 分组 / 合并 C 条 / 质量问题 D 条 + 代表例）
```

## 出口条件（进度自检）

审核范围内 finding 逐条有 verdict（含 extensions 证据引用）；新 finding 全部通过 v2 schema + reference rules + 双语合同校验；质量问题有 diagnostics 记录；summary 重算与 findings 一致；`--original` 校验确认原 finding 核心字段未动。完成后向用户输出一次中文结构化摘要，并说明：`not_needed` 条目可在下游迁移编排时跳过或降级、`uncertain` 条目建议人工复核。

## Subagent

| Subagent | 角色 | 读写属性 |
| -------- | ---- | -------- |
| [`riscv-enhance-scan-worker`](agents/riscv-enhance-scan-worker.md) | 按 finding 分块审核 / 按维度补充扫描，返回结构化 verdict 与候选；定义在本技能 `agents/` | 只读 |

## 失败回流

| 发现位置 | 回流位置 |
| -------- | -------- |
| 输入缺失 / schemaVersion 非 2.0 / 协议校验失败 | 向用户说明并停止（不代跑 kb-scanner，不修补 v2 文件——封闭 schema 不做自主修补） |
| verdict 证据不足或两次结论冲突 | 二次审核（换 worker 或主 Agent 复核）；仍冲突保守标 `uncertain` |
| 新 finding 与既有 finding 重叠 | 本技能合并裁决：并入既有 finding 的 extensions 备注（merge_candidate），不重复入册 |
| 终检不通过 | 修复合成产物后重检；连续 3 轮同类型失败向用户汇报 |

## 脚本与资源

| 资产 | 路径 | 用途 |
| ---- | ---- | ---- |
| 三段细则 | [references/enhance_scan.md](references/enhance_scan.md) | verdict 判据、补充维度、新 finding 构造、summary 重算 |
| 协议冻结副本 | `references/protocol/scan-result-v2.schema.json` + `-vocabulary.json` + `-reference-rules.json` | 校验与构造的唯一依据（schemaVersion 2.0；协议演进以 RvPort 仓库为准，更新副本须整体替换并回归测试） |
| 协议校验器 | `scripts/validate_enhanced_result.py` | schema + reference rules + 增强附加规则（双语、extensions、核心字段不动） |
| 校验器依赖 | `scripts/requirements.txt` | `jsonschema`（缺失时按脚本提示安装） |
| 测试夹具 | `tests/` | 最小合法 scan-result + 违规样例（校验器冒烟测试） |

## 自主运行原则（本技能子集）

以 v1 协议 `${RISCV_SKILLS_ROOT}/riscv-scan/references/scan_result_protocol.md` 第 9 节为共同基底（Subagent 不直接向用户提问、结构化摘要时机等；本技能不携带 v1 协议副本），本技能专属决策：

| 决策点 | 默认行为 |
| ------ | -------- |
| 重新运行 kb-scanner | **否**——输入产物只读；扫描器缺失/失败不代跑 |
| verdict 置信度 | 必须引用 fact/occurrences 证据行；需要编译/运行才能确认的一律 `uncertain` |
| 结论冲突 | 换 worker 或主 Agent 复核一轮；仍冲突保守标 `uncertain`，不强行裁决 |
| 没有新发现 | 明确说明「未发现静态扫描遗漏项」，不为凑数硬造条目 |
| readiness 判定 | 沿用原值，**永不改动**（升与降都不行，降级交给下游迁移流程判定；静态证据不证明 ready） |

**反模式黑名单（本技能）**："conclusion 说 blocking 就直接信？"（回看 evidenceChain 原始证据）、"证据不足要不要判成 needs_migration 求稳？"（不得反向洗白，标 uncertain）、"要不要直接改原 finding 的 conclusion？"（核心字段封闭，裁决写 extensions）、"新 finding 要不要补英文建议？"（双语必填，不得省略或 null）、"readiness 太悲观要不要调低/调高？"（沿用原值，升降都不改）、"要不要顺手修原 finding 的行号？"（质量问题记 diagnostics，不改原 finding）。
