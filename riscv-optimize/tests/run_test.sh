#!/usr/bin/env bash
# Copyright 2026 ZTE Corporation
# SPDX-License-Identifier: Apache-2.0
# riscv-optimize 脚本回归测试（无工具链依赖，纯 bash/grep + 可选 llvm-mca/gcc）：
#   1. clean_asm_for_mca.sh：四种参数组合 + 清洗规则 + 同路径拒绝 + 带空格路径；
#   2. llvm_mca_env.sh：env.sh/env.d 生成 + 幂等快路径（不实际下载）；
#   3. perf_cnt.h：双架构编译（有交叉 gcc 时）+ x86 桩守卫输出（有本机 gcc 时）。
# 用法：bash tests/run_test.sh
set -u
SKILL_ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"; rm -rf "$(dirname "$0")/../resources/env.d" "$(dirname "$0")/../resources/env.sh"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS | $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL | $1"; }

echo "== 1. clean_asm_for_mca.sh =="
S="$SKILL_ROOT/scripts/clean_asm_for_mca.sh"
cat > "$WORK/in.s" <<'EOF'
	.text
	.attribute	4, 16
	.globl	sumsq
sumsq:
	addi	sp,sp,-32
	.cfi_def_cfa 14, 32
	vle32.v	v1,0(a1)  /* load */
	vadd.vv	v2,v2,v2
# LLVM-MCA-BEGIN hot
	ret
# LLVM-MCA-END hot
EOF
cp "$WORK/in.s" "$WORK/orig.s"
# 1a 文件→stdout：不改写输入、输出含指令与标签
bash "$S" "$WORK/in.s" - > "$WORK/out1.s" 2>/dev/null
if grep -q "sumsq:" "$WORK/out1.s" && grep -q "LLVM-MCA-BEGIN" "$WORK/out1.s" \
   && ! grep -qE "globl|attribute|cfi_" "$WORK/out1.s" \
   && cmp -s "$WORK/in.s" "$WORK/orig.s" \
   && grep -q "// cleansed" "$WORK/out1.s"; then
  ok "文件→stdout：清洗正确、输入未被改写"
else
  bad "文件→stdout：清洗或只读语义损坏"
fi
# 1b stdin→stdout
if printf '\t.text\nvadd.vv v1,v2,v3\n' | bash "$S" - - | grep -q "vadd"; then
  ok "stdin→stdout"
else bad "stdin→stdout"; fi
# 1c stdin→文件
if printf '\t.text\nvadd.vv v1,v2,v3\n' | bash "$S" - "$WORK/o3.s" && grep -q "vadd" "$WORK/o3.s"; then
  ok "stdin→文件"
else bad "stdin→文件"; fi
# 1d 文件→文件
if bash "$S" "$WORK/in.s" "$WORK/o4.s" && grep -q "sumsq:" "$WORK/o4.s"; then
  ok "文件→文件"
else bad "文件→文件"; fi
# 1e 同路径拒绝
if bash "$S" "$WORK/in.s" "$WORK/in.s" 2>/dev/null; then
  bad "同路径未拒绝"
else
  ok "同路径输出拒绝（exit 非 0）"
fi
# 1f 带空格路径
mkdir -p "$WORK/dir with space" && cp "$WORK/in.s" "$WORK/dir with space/a s.s"
if bash "$S" "$WORK/dir with space/a s.s" - 2>/dev/null | grep -q "sumsq:"; then
  ok "带空格路径"
else bad "带空格路径"; fi

echo "== 2. llvm_mca_env.sh（快路径 + env 生成，用假二进制）=="
mkdir -p "$WORK/asset/llvm-mca/bin"
printf '#!/bin/sh\necho "LLVM version 22.1.5 (fake)"\n' > "$WORK/asset/llvm-mca/bin/llvm-mca"
chmod +x "$WORK/asset/llvm-mca/bin/llvm-mca"
# 从真实位置执行（脚本按 BASH_SOURCE 自解析 SKILL_ROOT）；产物写入技能 resources/，
# 测试结束统一清理（运行时产物本就不入库）
if RISCV_ASSET_ROOT="$WORK/asset" bash "$SKILL_ROOT/resources/llvm_mca_env.sh" >/dev/null 2>&1 \
   && [[ -f "$SKILL_ROOT/resources/env.sh" ]] \
   && grep -q "llvm-mca" "$SKILL_ROOT/resources/env.d/25-llvm-mca.sh"; then
  ok "快路径生成 env.sh/env.d"
else
  bad "快路径生成 env.sh/env.d"
fi
# 幂等：同一 asset root 再跑一次，必须走"已存在"快路径（不触发下载）
OUT2="$(RISCV_ASSET_ROOT="$WORK/asset" bash "$SKILL_ROOT/resources/llvm_mca_env.sh" 2>&1)"
if echo "$OUT2" | grep -q "已存在"; then
  ok "幂等（重复执行走已存在快路径）"
else bad "幂等"; fi

echo "== 3. perf_cnt.h =="
if command -v riscv64-unknown-linux-gnu-gcc >/dev/null 2>&1; then
  if riscv64-unknown-linux-gnu-gcc -O2 -march=rv64gc -mabi=lp64d -c -o /dev/null -x c "$SKILL_ROOT/resources/perf_cnt.h" 2>/dev/null; then
    ok "RV 交叉编译"
  else bad "RV 交叉编译"; fi
else
  echo "  SKIP | 无交叉 gcc"
fi
if command -v gcc >/dev/null 2>&1; then
  cat > "$WORK/stub.c" <<'EOF'
#include "perf_cnt.h"
static void nop(void) {}
int main(void) { uint64_t i, c; perf_median5(nop, 0, &i, &c);
  perf_report("stub", i, c, 100); return 0; }
EOF
  OUT="$(gcc -O2 -I "$SKILL_ROOT/resources" "$WORK/stub.c" -o "$WORK/stub" && "$WORK/stub" 2>&1)"
  if echo "$OUT" | grep -q "PERF_CNT_UNAVAILABLE"; then
    ok "x86 桩守卫输出标记"
  else bad "x86 桩守卫输出标记"; fi
else
  echo "  SKIP | 无本机 gcc"
fi

echo "== 结果：$PASS 通过 / $FAIL 失败 =="
[[ $FAIL -eq 0 ]]
