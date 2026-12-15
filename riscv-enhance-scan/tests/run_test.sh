#!/usr/bin/env bash
# Copyright 2026 ZTE Corporation
# SPDX-License-Identifier: Apache-2.0
# riscv-enhance-scan 校验器冒烟测试：
#   1. 输入预检模式：--input-only 对原始产物应通过（历史 finding 无 suggestion_en 属合法）；
#   2. 输出门禁正向：合法 enhanced fixture（相对 original）应通过（exit 0）；
#   3. 负向注入：多类违规应逐项拦截（双语/封闭/枚举/五态/沿用字段/排序/merge 等）。
# 用法：bash tests/run_test.sh   （在技能根或任意目录均可执行；依赖 python3 + jsonschema）
set -u
SKILL_ROOT=$(cd "$(dirname "$0")/.." && pwd)
V="$SKILL_ROOT/scripts/validate_enhanced_result.py"
ORIG="$SKILL_ROOT/tests/fixture-original.json"
ENH="$SKILL_ROOT/tests/fixture-enhanced.json"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "== 1. 输入预检模式（--input-only）=="
if python3 "$V" --input-only "$ORIG" >/dev/null 2>&1; then
    echo "  PASS：原始产物通过预检（历史 finding 缺英文建议不误报）"
else
    echo "  FAIL：原始产物被预检误拒"; exit 1
fi

echo "== 2. 输出门禁正向（--original + --expect-enhanced）=="
if python3 "$V" --original "$ORIG" --expect-enhanced "$ENH" >/dev/null 2>&1; then
    echo "  PASS（exit 0）"
else
    echo "  FAIL：合法文件未通过"; exit 1
fi

echo "== 3. 负向注入（违规必须逐项拦截）=="
python3 - "$V" "$ORIG" "$ENH" "$WORK" <<'PYEOF'
import copy, json, subprocess, sys
from pathlib import Path

V, orig_p, enh_p, work = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4])
base = json.loads(enh_p.read_text(encoding="utf-8"))
REVIEW = "org.rvport.kb-scanner.enhance-review"
MERGE = "org.rvport.kb-scanner.enhance-merge"

cases = [
    # --- 双语合同与增强层 ---
    ("新 finding 删 suggestion_en（双语合同）",
     lambda m: m["findings"][0]["conclusion"].pop("suggestion_en")),
    ("原 finding conclusion.severity 被改（核心字段封闭）",
     lambda m: m["findings"][1]["conclusion"].__setitem__("severity", "critical")),
    ("原 finding 被删除（APPEND ONLY）",
     lambda m: m.__setitem__("findings", m["findings"][:1])),
    ("verdict 用自造值（冻结枚举外）",
     lambda m: m["findings"][1]["extensions"][REVIEW].__setitem__("verdict", "false_positive")),
    ("not_needed 缺 reason_category",
     lambda m: m["findings"][1]["extensions"][REVIEW].pop("reason_category")),
    ("reason_category 用已移除的 scope_out",
     lambda m: m["findings"][1]["extensions"][REVIEW].__setitem__("reason_category", "scope_out")),
    ("needs_migration 无 evidence 引用",
     lambda m: (m["findings"][1]["extensions"][REVIEW].__setitem__("verdict", "needs_migration"),
                m["findings"][1]["extensions"][REVIEW].__setitem__("evidence", []),
                m["findings"][1]["extensions"][REVIEW].__setitem__("reason_category", None))),
    ("非 not_needed 却带 reason_category（needs_migration + inactive_branch）",
     lambda m: (m["findings"][1]["extensions"][REVIEW].__setitem__("verdict", "needs_migration"),
                m["findings"][1]["extensions"][REVIEW].__setitem__("confidence", "medium"))),
    ("非 not_needed 的 reason_category 为空字符串（应仅接受 null/缺省）",
     lambda m: (m["findings"][1]["extensions"][REVIEW].__setitem__("verdict", "uncertain"),
                m["findings"][1]["extensions"][REVIEW].__setitem__("reason_category", ""),
                m["findings"][1]["extensions"][REVIEW].__setitem__("confidence", "medium"))),
    ("merge 扩展挂在新 finding 上（只允许既有 finding）",
     lambda m: m["findings"][0].setdefault("extensions", {}).__setitem__(
         MERGE, {"merged_candidate_ids": ["enh-x-1"], "summary": "s", "merged_by": "w1"})),
    ("evidence.lines 格式非法",
     lambda m: m["findings"][1]["extensions"][REVIEW]["evidence"][0].__setitem__("lines", "38~42")),
    ("enhance-review 缺 reviewed_by",
     lambda m: m["findings"][1]["extensions"][REVIEW].pop("reviewed_by")),
    ("confidence 用枚举外值",
     lambda m: m["findings"][1]["extensions"][REVIEW].__setitem__("confidence", "low")),
    ("uncertain 却标 confidence=high（自相矛盾）",
     lambda m: (m["findings"][1]["extensions"][REVIEW].__setitem__("verdict", "uncertain"),
                m["findings"][1]["extensions"][REVIEW].pop("reason_category"),
                m["findings"][1]["extensions"][REVIEW].__setitem__("confidence", "high"))),
    ("merge 扩展缺 merged_candidate_ids",
     lambda m: m["findings"][1].setdefault("extensions", {}).__setitem__(
         MERGE, {"summary": "x", "merged_by": "w1"})),
    ("merge 扩展缺 summary",
     lambda m: m["findings"][1].setdefault("extensions", {}).__setitem__(
         MERGE, {"merged_candidate_ids": ["enh-x-1"], "merged_by": "w1"})),
    ("扩展键越出 org.rvport 命名空间",
     lambda m: m["findings"][1].setdefault("extensions", {}).__setitem__("my-note", {})),
    # --- 五态与链路 ---
    ("complete 链注入 break（chain.complete-has-no-break）",
     lambda m: m["findings"][1]["evidenceChain"].__setitem__("breaks", [
         {"id": "b1", "status": "partial", "reasonCode": "missing_reference",
          "stage": "x", "candidateStepIds": []}])),
    ("partial 链删 breaks（洗白证据不足）",
     lambda m: (m["findings"][0]["evidenceChain"].__setitem__("breaks", []),
                m["findings"][0]["evidenceChain"].__setitem__("reasonCodes", []))),
    ("highlight 伪造（行不在 context.lines）",
     lambda m: m["findings"][1]["fact"]["primaryLocation"]["context"].__setitem__(
         "highlights", [{"line": 999, "startColumn": 1, "endColumn": 5}])),
    ("source.file 含 .. 父目录穿越",
     lambda m: m["findings"][0]["fact"]["primaryLocation"].__setitem__("file", "../escape/src.c")),
    ("finding id 含非法字符 /",
     lambda m: m["findings"][0]["id"].__setitem__("__class__", None) if False else m["findings"].__setitem__(
         0, {**m["findings"][0], "id": "enh-arch_probe/src/cpu.c-L17-cpuid_vendor"})),
    ("finding id 重复",
     lambda m: m["findings"].__setitem__(1, {**m["findings"][1], "id": m["findings"][0]["id"]})),
    # （findings 字典序门禁已移除：顺序不承载协议语义，不再作为负向用例。
    #   对应正向用例见第 4 段「乱序 findings 应被接受」。）
    ("非 code step 伪造 source",
     lambda m: m["findings"][0]["evidenceChain"]["steps"][0].__setitem__(
         "kind", "knowledge_match")),
    # --- 沿用字段与计数 ---
    ("summary.readiness 被改动（沿用字段，升降都不行）",
     lambda m: m["summary"].__setitem__("readiness", "ready")),
    ("summary.readiness 降级也被拦（沿用原值）",
     lambda m: m["summary"].__setitem__("readiness", "unknown")),
    ("summary.status 被改动",
     lambda m: m["summary"].__setitem__("status", "complete")),
    ("summary.findings 与实际长度不一致",
     lambda m: m["summary"].__setitem__("findings", 99)),
    ("summary.blocking 重算不一致",
     lambda m: m["summary"].__setitem__("blocking", 1)),
    ("summary.hints 重算不一致",
     lambda m: m["summary"].__setitem__("hints", 0)),
    ("summary.countUnit 非法",
     lambda m: m["summary"].__setitem__("countUnit", "occurrence")),
    ("project 对象被改动",
     lambda m: m["project"].__setitem__("filesAnalyzed", 0)),
    ("scan 元信息被改动",
     lambda m: m["scan"].__setitem__("id", "scan-hijacked")),
]

failed = 0
for label, mutate in cases:
    m = copy.deepcopy(base)
    mutate(m)
    tmp = work / "neg.json"
    tmp.write_text(json.dumps(m, ensure_ascii=False), encoding="utf-8")
    r = subprocess.run(["python3", V, "--original", str(orig_p), "--expect-enhanced", str(tmp)],
                       capture_output=True, text=True)
    if r.returncode == 1:
        print(f"  PASS拦截 | {label}")
    else:
        print(f"  !!漏检  | {label}（exit={r.returncode}）")
        failed += 1
sys.exit(1 if failed else 0)
PYEOF
NEG=$?
if [ "$NEG" -eq 0 ]; then
    echo "  全部负向用例拦截成功"
else
    echo "  存在漏检"; exit 1
fi

echo "== 4. 顺序自由（findings 乱序应被接受）=="
# 门禁已移除：顺序不承载协议语义（平台复核清单顺序由业务决策决定）。
if python3 - "$V" "$ORIG" "$ENH" <<'PYEOF'
import copy, json, subprocess, sys
from pathlib import Path
V, orig_p, enh_p = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
m = json.loads(enh_p.read_text(encoding="utf-8"))
m["findings"] = list(reversed(m["findings"]))
tmp = Path("/tmp") / "order-free-enhanced.json"
tmp.write_text(json.dumps(m, ensure_ascii=False), encoding="utf-8")
r = subprocess.run(["python3", V, "--original", str(orig_p), "--expect-enhanced", str(tmp)],
                   capture_output=True, text=True)
sys.exit(0 if r.returncode == 0 else 1)
PYEOF
then
    echo "  PASS：乱序 enhanced 通过（顺序不承载语义）"
else
    echo "  FAIL：乱序 enhanced 被拒（字典序门禁回归？）"; exit 1
fi

echo "== 冒烟测试全部通过 =="
