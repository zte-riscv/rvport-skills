#!/usr/bin/env python3
# Copyright 2026 ZTE Corporation
# SPDX-License-Identifier: Apache-2.0
"""scan-result-enhanced.json 校验器（riscv-enhance-scan 技能主 Agent 门禁）。

两种模式：
1. 输入预检（--input-only PATH）：只跑 schema + reference rules + static scope，
   不施加增强层规则（kb-scanner 原始产物的 finding 可以没有 suggestion_en，
   双语合同只约束本技能新增的 finding，用于入口前置条件检查）。
2. 输出门禁（--original ORIGINAL --expect-enhanced ENHANCED）：在 1 的基础上
   追加增强层——双语合同（仅新 finding）、extensions 命名空间、enhance-review
   结构、核心字段不动、APPEND ONLY、summary/project/scan 沿用字段一致、排序。

退出码：0=通过；1=校验失败；2=用法/环境错误。

用法：
    python3 validate_enhanced_result.py --input-only scan-result.json          # 入口预检
    python3 validate_enhanced_result.py --original scan-result.json \
        --expect-enhanced scan-result-enhanced.json                            # 输出门禁
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

DEFAULT_SCHEMA_VERSION = "2.0"
EXT_NAMESPACE_PATTERN = re.compile(
    r"^org\.rvport\.kb-scanner\.[a-z0-9]+(?:[.-][a-z0-9]+)*$"
)
REVIEW_EXT_KEY = "org.rvport.kb-scanner.enhance-review"
MERGE_EXT_KEY = "org.rvport.kb-scanner.enhance-merge"
VERDICTS = {"not_needed", "needs_migration", "uncertain", "scope_out"}
REASON_CATEGORIES = {
    "dead_code",
    "inactive_branch",
    "guarded_for_riscv",
    "equivalent_semantics",
    "non_arch_dependency",
    "test_only",
}
EVIDENCE_SOURCE_PATTERN = re.compile(
    r"^(fact\.primaryLocation|occurrences\[\d+\]\.location|evidenceChain\.steps\[\d+\]\.source)$"
)
EVIDENCE_LINES_PATTERN = re.compile(r"^\d+(-\d+)?(,\d+(-\d+)?)*$")
CONFIDENCE_VALUES = {"high", "medium"}
COMPLETION_STATUSES = {"complete", "partial", "ambiguous", "inactive", "unknown"}
INCOMPLETE = {"partial", "ambiguous", "unknown"}
ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]*$")
SOURCE_FILE_PATTERN = re.compile(
    r"^(?!/)(?![A-Za-z]:)(?!.*(?:^|/)\.\.(?:/|$))(?!.*\\).+$"
)
CONTEXT_BUDGET = {"max_lines": 256, "max_characters": 65536}


def load_json(path: Path) -> dict:
    try:
        with path.open("r", encoding="utf-8") as fh:
            return json.load(fh)
    except OSError as exc:
        fail(f"无法读取文件 {path}: {exc}")
        raise  # unreachable, keeps type-checkers happy
    except json.JSONDecodeError as exc:
        fail(f"JSON 解析失败 {path}: {exc}（写回前应自检括号闭合）")
        raise


def fail(message: str) -> None:
    print(f"[FAIL] {message}", file=sys.stderr)
    global _FAILED
    _FAILED = True


_FAILED = False


def warn(message: str) -> None:
    print(f"[WARN] {message}", file=sys.stderr)


# ---------------------------------------------------------------- schema layer


def validate_schema(data: dict, schema: dict) -> None:
    try:
        import jsonschema
    except ImportError:
        warn("未安装 jsonschema，跳过 schema 层校验（pip install jsonschema）；"
             "继续做规则层校验——但发布前必须补过 schema 校验。")
        return
    validator_cls = jsonschema.Draft202012Validator
    validator_cls.check_schema(schema)
    validator = validator_cls(schema)
    for error in sorted(validator.iter_errors(data), key=lambda e: list(e.path)):
        loc = ".".join(str(p) for p in error.path) or "<root>"
        fail(f"schema 违规 @{loc}: {error.message}")


# --------------------------------------------------------- reference rules layer


def _check_chain(finding: dict) -> None:
    chain = finding.get("evidenceChain", {})
    status = chain.get("status")
    steps = chain.get("steps", [])
    edges = chain.get("edges", [])
    breaks = chain.get("breaks", [])
    primary = chain.get("primaryPath", [])
    step_ids = [s.get("id") for s in steps]
    step_set = set(step_ids)
    if len(step_ids) != len(step_set):
        fail(f"{finding.get('id')}: evidenceChain step id 重复")
    root = chain.get("rootStepId")
    if root not in step_set:
        fail(f"{finding.get('id')}: rootStepId {root!r} 不解析到 steps")
    seen = set()
    for pid in primary:
        if pid not in step_set:
            fail(f"{finding.get('id')}: primaryPath {pid!r} 不解析到 steps")
        if pid in seen:
            fail(f"{finding.get('id')}: primaryPath id 重复 {pid!r}")
        seen.add(pid)
    step_by_id = {s["id"]: s for s in steps if s.get("id")}
    for edge in edges:
        if edge.get("fromStepId") not in step_set or edge.get("toStepId") not in step_set:
            fail(f"{finding.get('id')}: edge {edge.get('id')!r} 端点不解析")
    connected = {(e.get("fromStepId"), e.get("toStepId")) for e in edges}
    for a, b in zip(primary, primary[1:]):
        if (a, b) not in connected:
            fail(f"{finding.get('id')}: primaryPath 相邻 {a}→{b} 无 edge 连接")
    for brk in breaks:
        for ref in ([brk.get("fromStepId")] + list(brk.get("candidateStepIds", []))):
            if ref is not None and ref not in step_set:
                fail(f"{finding.get('id')}: break {brk.get('id')!r} 引用 {ref!r} 不解析")
    has_break = len(breaks) > 0
    reason_codes = chain.get("reasonCodes", [])
    if status == "complete" and has_break:
        fail(f"{finding.get('id')}: complete 链却含 breaks（chain.complete-has-no-break）")
    if status == "complete" and reason_codes:
        fail(f"{finding.get('id')}: complete 链却含 reasonCodes")
    if status in INCOMPLETE and not has_break:
        fail(f"{finding.get('id')}: {status} 链必须至少一个 break（chain.incomplete-has-break）")
    if status in INCOMPLETE and not reason_codes:
        fail(f"{finding.get('id')}: {status} 链必须至少一个 reasonCode")
    for step in steps:
        kind = step.get("kind")
        has_source = "source" in step
        code_kinds = {
            "build_selector", "target_selection", "source_selection", "source_evidence",
            "macro_invocation", "macro_definition", "macro_replacement", "intrinsic_call",
            "vector_type", "compiler_flag", "test_asset",
        }
        if kind in code_kinds and not has_source:
            fail(f"{finding.get('id')}: code step {step.get('id')!r} 缺 source")
        if kind in {"knowledge_match", "classification", "assessment"} and has_source:
            fail(f"{finding.get('id')}: non-code step {step.get('id')!r} 伪造了 source")


def _check_source(source: dict, where: str) -> None:
    file_path = source.get("file", "")
    if not SOURCE_FILE_PATTERN.match(file_path):
        fail(f"{where}: source.file 违规（须项目相对、无 .. 、无反斜杠）：{file_path!r}")
    span = source.get("span", {})
    start = span.get("start", {})
    end = span.get("end", {})
    try:
        sl, sc = start["line"], start["column"]
        el, ec = end["line"], end["column"]
    except (KeyError, TypeError):
        fail(f"{where}: span 缺 start/end position")
        return
    if not (sl >= 1 and sc >= 1 and el >= 1 and ec >= 1):
        fail(f"{where}: span 坐标必须一基")
    if (el, ec) < (sl, sc):
        fail(f"{where}: span end 早于 start（end-exclusive 语义）")
    ctx = source.get("context", {})
    lines = ctx.get("lines", [])
    if len(lines) > CONTEXT_BUDGET["max_lines"]:
        fail(f"{where}: context 超行预算 {len(lines)} > 256 且未截断")
    chars = sum(len(l.get("text", "")) for l in lines)
    if chars > CONTEXT_BUDGET["max_characters"]:
        fail(f"{where}: context 超字符预算且未截断")
    budget = ctx.get("budget", {})
    if lines and budget.get("truncated") is not True:
        if len(lines) >= CONTEXT_BUDGET["max_lines"] or chars >= CONTEXT_BUDGET["max_characters"]:
            fail(f"{where}: 触及预算但 budget.truncated != true")
    line_numbers = [l.get("line") for l in lines]
    if line_numbers != sorted(set(line_numbers)):
        fail(f"{where}: context 行号须严格递增且唯一")
    highlight_lines = {h.get("line") for h in ctx.get("highlights", [])}
    for hl in highlight_lines:
        if hl not in line_numbers:
            fail(f"{where}: highlight 行 {hl!r} 不在 context.lines 中")


def validate_reference_rules(data: dict) -> None:
    findings = data.get("findings", [])
    ids = [f.get("id") for f in findings]
    if len(ids) != len(set(ids)):
        dupes = sorted({i for i in ids if ids.count(i) > 1})
        fail(f"finding id 重复: {dupes}")
    # vocabulary.stableOrdering.findings = ["id"]：findings 必须按 id 字典序排列
    if ids != sorted(ids):
        order = [i for i in ids if i is not None]
        fail(f"findings 未按 id 字典序排序（stable-order）：{order[:4]}{'...' if len(order) > 4 else ''}")
    for finding in findings:
        fid = finding.get("id", "<no-id>")
        occurrences = finding.get("occurrences", [])
        occ_ids = [o.get("id") for o in occurrences]
        if len(occ_ids) != len(set(occ_ids)):
            fail(f"{fid}: occurrence id 重复")
        if not occurrences:
            fail(f"{fid}: occurrences 为空（schema minItems 应已拦截）")
        if finding.get("primaryOccurrenceId") not in set(occ_ids):
            fail(f"{fid}: primaryOccurrenceId 不解析")
        # stable-order：occurrences 按 [file, start.line, start.column, id] 排序
        occ_keys = [
            (
                (o.get("location") or {}).get("file", ""),
                ((o.get("location") or {}).get("span", {}).get("start", {}) or {}).get("line", 0),
                ((o.get("location") or {}).get("span", {}).get("start", {}) or {}).get("column", 0),
                o.get("id", ""),
            )
            for o in occurrences
        ]
        if occ_keys != sorted(occ_keys):
            fail(f"{fid}: occurrences 未按 stable-order（file/line/column/id）排序")
        for occ in occurrences:
            _check_source(occ.get("location", {}), f"{fid}/{occ.get('id')}")
            if occ.get("status") in INCOMPLETE and not occ.get("reasonCodes"):
                fail(f"{fid}/{occ.get('id')}: {occ.get('status')} 必须带 reasonCodes")
        _check_chain(finding)
        fact = finding.get("fact", {})
        if fact:
            _check_source(fact.get("primaryLocation", {}), f"{fid}/fact")
    for diag in data.get("diagnostics", []):
        if diag.get("count", 1) < 1:
            fail(f"diagnostic {diag.get('id')!r}: count 必须 ≥1")
        # 上游冻结协议（schema + reference rules）对 diagnostic 关联零强制：
        # kb-scanner 真实产物存在 findingIds/refs 同时为空的合法条目
        # （如 assessor.provisional / classifier.unknown-results 等项目级诊断）。
        # 附加的"至少一项关联"属越权加严，会拒收合法上游产物——不再强制。


def validate_static_scope(data: dict) -> None:
    scope = data.get("scan", {}).get("scope", {})
    if scope.get("staticAnalysisOnly") is not True:
        fail("scan.scope.staticAnalysisOnly 必须 true")
    for key in ("compiled", "linked", "testsExecuted"):
        if scope.get(key) is not False:
            fail(f"scan.scope.{key} 必须 false（静态边界）")


# ------------------------------------------------------------- enhancement layer


def _finding_core_fingerprint(finding: dict) -> str:
    core = {k: v for k, v in finding.items() if k != "extensions"}
    payload = json.dumps(core, sort_keys=True, ensure_ascii=False)
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def validate_enhancement(data: dict, original: dict | None, expect_summary: bool) -> None:
    original_fps = {}
    if original is not None:
        for f in original.get("findings", []):
            original_fps[f.get("id")] = _finding_core_fingerprint(f)
    enhanced_by_id = {}
    findings = data.get("findings", [])
    for f in findings:
        fid = f.get("id")
        enhanced_by_id[fid] = f
        is_new = fid not in original_fps
        ext = f.get("extensions", {})
        for key in ext:
            if not EXT_NAMESPACE_PATTERN.match(key):
                fail(f"{fid}: 扩展键 {key!r} 不在 org.rvport.kb-scanner.* 命名空间")
        review = ext.get(REVIEW_EXT_KEY)
        if review is not None:
            validate_review_ext(fid, review)
        merge = ext.get(MERGE_EXT_KEY)
        if merge is not None:
            validate_merge_ext(fid, merge, is_new=is_new)
        conclusion = f.get("conclusion", {})
        if is_new:
            validate_bilingual(fid, conclusion)
        if original is not None and not is_new:
            if _finding_core_fingerprint(f) != original_fps[fid]:
                fail(
                    f"{fid}: 核心（非 extensions）字段被改动——输入只读，"
                    f"审核结论只能写 {REVIEW_EXT_KEY}"
                )
    if original is not None:
        for fid, fp in original_fps.items():
            if fid not in enhanced_by_id:
                fail(f"{fid}: 原 finding 被删除（APPEND ONLY 被破坏）")
    if expect_summary:
        validate_summary(data, original)
        validate_kept_objects(data, original)


def validate_merge_ext(fid: str, merge: dict, is_new: bool) -> None:
    # merge_candidate 扩展（键 org.rvport.kb-scanner.enhance-merge）：
    # 只允许出现在既有 finding（非新增）上，结构冻结
    if is_new:
        fail(f"{fid}: enhance-merge 扩展只允许出现在既有 finding 上（新 finding 应独立入册，"
             f"而非并入他人）")
    merged_ids = merge.get("merged_candidate_ids", [])
    if not isinstance(merged_ids, list) or not merged_ids:
        fail(f"{fid}: enhance-merge.merged_candidate_ids 必须为非空数组（新候选 finding id 列表）")
    elif len(merged_ids) != len(set(merged_ids)):
        # merged_candidate_ids 指向的新候选可以不在本文件 findings 中
        # （候选全文不落盘，见 enhance_scan.md 2.3b），仅做类型与去重检查
        fail(f"{fid}: enhance-merge.merged_candidate_ids 含重复 id")
    summary_text = (merge.get("summary") or "").strip()
    if not summary_text:
        fail(f"{fid}: enhance-merge.summary（新发现摘要）为空")
    merged_by = merge.get("merged_by")
    if not merged_by:
        fail(f"{fid}: enhance-merge 缺 merged_by")


def validate_review_ext(fid: str, review: dict) -> None:
    verdict = review.get("verdict")
    if verdict not in VERDICTS:
        fail(f"{fid}: enhance-review.verdict 非法：{verdict!r}")
    category = review.get("reason_category")
    if verdict == "not_needed":
        if category not in REASON_CATEGORIES:
            fail(f"{fid}: not_needed 必须带合法 reason_category，得到 {category!r}")
    elif category is not None:
        fail(f"{fid}: verdict={verdict} 时 reason_category 应为 null/缺省（仅 not_needed 归因，"
             f"不接受空字符串）")
    evidences = review.get("evidence", [])
    if verdict in {"not_needed", "needs_migration"} and not evidences:
        fail(f"{fid}: verdict={verdict} 必须附至少 1 条 evidence 引用")
    # uncertain / scope_out 不强制 evidence（可能确无可引位置），有则同格式校验
    for ev in evidences:
        src = ev.get("source", "")
        if not EVIDENCE_SOURCE_PATTERN.match(src):
            fail(f"{fid}: evidence.source {src!r} 必须引用 finding 内已有位置")
        if not ev.get("lines") or not ev.get("reading"):
            fail(f"{fid}: evidence 缺 lines/reading")
        if not EVIDENCE_LINES_PATTERN.match(str(ev.get("lines", ""))):
            fail(f"{fid}: evidence.lines 格式非法（应为 \"N\" / \"N-M\" / 逗号分隔）：{ev.get('lines')!r}")
    reviewed_by = review.get("reviewed_by")
    if not reviewed_by:
        fail(f"{fid}: enhance-review 缺 reviewed_by")
    confidence = review.get("confidence")
    if confidence is not None and confidence not in CONFIDENCE_VALUES:
        fail(f"{fid}: enhance-review.confidence 非法（high|medium）：{confidence!r}")
    if verdict == "uncertain" and confidence == "high":
        fail(f"{fid}: verdict=uncertain 的 confidence 不得为 high（证据不足即非高置信）")


def validate_bilingual(fid: str, conclusion: dict) -> None:
    zh = (conclusion.get("suggestion") or "").strip()
    en = (conclusion.get("suggestion_en") or "").strip()
    if not zh:
        fail(f"新 finding {fid}: conclusion.suggestion（中文）为空——双语建议合同要求非空")
    if not en:
        fail(f"新 finding {fid}: conclusion.suggestion_en（英文）为空——双语建议合同要求非空")


def validate_summary(data: dict, original: dict | None) -> None:
    summary = data.get("summary", {})
    findings = data.get("findings", [])
    total = len(findings)
    checks = {
        "findings": (summary.get("findings"), total),
        "blocking": (
            summary.get("blocking"),
            sum(1 for f in findings if f.get("conclusion", {}).get("blocking") is True),
        ),
        "hints": (
            summary.get("hints"),
            sum(
                1
                for f in findings
                if "hint" in str(f.get("conclusion", {}).get("findingType", "")).lower()
            ),
        ),
        "inactiveOrGuarded": (
            summary.get("inactiveOrGuarded"),
            sum(
                1
                for f in findings
                if f.get("conclusion", {}).get("archReachability") in {"inactive", "not_selected"}
            ),
        ),
    }
    checks["issues"] = (summary.get("issues"), checks["findings"][1] - checks["hints"][1])
    for name, (declared, recomputed) in checks.items():
        if declared != recomputed:
            fail(f"summary.{name} 声明 {declared} 与重算 {recomputed} 不一致")
    if summary.get("countUnit") != "finding":
        fail('summary.countUnit 必须 "finding"')
    if original is not None:
        old = original.get("summary", {})
        # 沿用字段（含审计语义 status/reasonCodes）：增强步一律不得改动
        for keep in ("readiness", "files", "portabilityGaps", "referenceSources",
                     "references", "status", "reasonCodes"):
            if summary.get(keep) != old.get(keep):
                fail(
                    f"summary.{keep} 被改动（{old.get(keep)!r} → {summary.get(keep)!r}）；"
                    f"增强步不得改动 readiness 或沿用字段（升降都不行，降级交给下游迁移流程）"
                )


def validate_kept_objects(data: dict, original: dict | None) -> None:
    """#10：scan（非 extensions 部分）与 project 对象原值保留。"""
    if original is None:
        return
    if data.get("project") != original.get("project"):
        fail(
            "project 对象被改动——project 原值保留（含 filesAnalyzed/status/reasonCodes）；"
            "项目级事实不由增强步改写"
        )
    old_scan = {k: v for k, v in (original.get("scan") or {}).items() if k != "extensions"}
    new_scan = {k: v for k, v in (data.get("scan") or {}).items() if k != "extensions"}
    if old_scan != new_scan:
        fail(
            "scan 对象（非 extensions 部分）被改动——scan 元信息（id/tool/scope/"
            "artifactNames/knowledgeSources）原值保留"
        )


# ------------------------------------------------------------------------ main


def main(argv: list[str] | None = None) -> int:
    global _FAILED
    _FAILED = False
    parser = argparse.ArgumentParser(description="scan-result-enhanced 校验器")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--input-only", metavar="PATH",
                      help="输入预检模式：校验 kb-scanner 原始 scan-result.json 是否可作本技能输入"
                           "（只跑 schema + reference rules + 静态边界，不施加增强层规则）")
    mode.add_argument("--expect-enhanced", metavar="PATH",
                      help="输出门禁模式：校验增强结果文件（配合 --original 使用）")
    parser.add_argument("--original", metavar="PATH",
                        help="原始 scan-result.json（输出门禁模式下启用核心字段不动/沿用字段校验）")
    parser.add_argument("--schema-dir", metavar="DIR",
                        help="协议冻结副本目录（默认 <技能根>/references/protocol）")
    args = parser.parse_args(argv)

    schema_dir = (
        Path(args.schema_dir)
        if args.schema_dir
        else Path(__file__).resolve().parent.parent / "references" / "protocol"
    )
    schema_path = schema_dir / "scan-result-v2.schema.json"
    if not schema_path.exists():
        print(f"[环境错误] 找不到协议 schema：{schema_path}", file=sys.stderr)
        return 2

    if args.original and not args.expect_enhanced:
        print("[用法错误] --original 只能与 --expect-enhanced 搭配；输入预检请用 --input-only",
              file=sys.stderr)
        return 2

    schema = load_json(schema_path)

    if args.input_only:
        data = load_json(Path(args.input_only))
        validate_schema(data, schema)
        validate_reference_rules(data)
        validate_static_scope(data)
        if _FAILED:
            print("\n输入预检未通过（见上方 [FAIL] 条目）：该文件不能作为本技能输入。", file=sys.stderr)
            return 1
        print("输入预检通过：schema / reference rules / 静态边界合法，可作本技能输入。")
        return 0

    enhanced_path = Path(args.expect_enhanced)
    original_path = Path(args.original) if args.original else None

    data = load_json(enhanced_path)
    original = load_json(original_path) if original_path else None

    validate_schema(data, schema)
    validate_reference_rules(data)
    validate_static_scope(data)
    validate_enhancement(data, original, expect_summary=True)

    if _FAILED:
        print("\n校验未通过（见上方 [FAIL] 条目）。", file=sys.stderr)
        return 1
    print("校验通过：schema / reference rules / 静态边界 / 增强附加规则全部合法。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
