#!/usr/bin/env bash
# clean_asm_for_mca.sh — 把 GCC 交叉编译器 -S 输出的 RISC-V 汇编清洗成
# LLVM MC / llvm-mca 可解析的指令流（等价于 clang 管线的替代方案）。
#
# 背景：llvm-mca 底层用 LLVM MC 解析器，对 GNU as 风格汇编中的部分伪指令
#       和注释格式不兼容（最典型：.text 内行尾 /* */、.attribute/.size/.type
#       等描述性伪指令、间接符号修饰），直接喂入会 unexpected token 报错。
#
# 用法（stdin/stdout 用 "-" 表示）：
#   bash clean_asm_for_mca.sh <input.s|- > <output.s|- >
#   riscv64-unknown-linux-gnu-gcc -O3 -S -march=... foo.c -o - \
#     | bash clean_asm_for_mca.sh - - \
#     | llvm-mca -mtriple=riscv64-unknown-linux-gnu -mcpu=sifive-p870 -mattr=+v --all-stats
#
# 组合语义（显式约定，杜绝歧义）：
#   - -   ：stdin → stdout（纯管道，最常见的推荐用法）
#   文件 - ：文件 → stdout（只读输入文件，绝不改写它）
#   -  文件：stdin → 文件
#   文件 文件：输入文件 → 输出文件（不同路径；与输入同路径时报错拒绝）
#
# 处理规则（保守，逐条可解释）：
#   1. 删除 GNU 描述性/声明性伪指令行：.attribute/.file/.loc/.size/.type/
#      .ident/.section/.p2align/.align/.option/.abicalls/.nan/.module/
#      .text/.data/.bss/.globl/.local/.weak/.hidden/.protected/.ent/.end/
#      .frame/.mask/.fmask/.set/.gnu_attribute 等（llvm-mca 只需要指令流
#      与标签；.globl 等符号声明对静态分析无影响，删除以换取解析兼容）。
#      注意：按「行首伪指令」匹配，行内指令后跟的伪指令不删。
#   2. 删除 .cfi_* 行（CFI 调试框架指令）
#   2b. .option 行也删除。风险声明：.option rvc/norvc 影响汇编器的压缩编码
#       假设，但 llvm-mca 只做静态吞吐分析、不做编码压缩，且实测（LLVM 22，
#       RVC 目标）删除与否分析输出一致——删除不影响分析结论。若未来 LLVM
#       版本行为变化，回归测试（tests/run_test.sh）应覆盖 RVC 场景。
#   3. .text 段内行尾 /* */ 注释 → //（LLVM MC 不支持 C 风格行尾注释）；
#      行中块注释不在行尾的（如 `insn /* c */ more`）无法安全转换，原样保留
#      （若 llvm-mca 报错，按 mca_guide.md 3.3 处理）
#   4. 标签保留（llvm-mca 需要它们识别循环边界；用户可用 LLVM-MCA-BEGIN/END
#      进一步圈定热点范围）
#   5. 删除空行（可选，默认保留无妨）
#
# 注意：清洗只影响送入 llvm-mca 的视图，不改动工程源码。

set -euo pipefail

in="${1:--}"
out="${2:--}"

# 与输入相同的显式输出路径等于自毁，直接拒绝
if [[ "$in" != "-" && "$out" != "-" && "$in" == "$out" ]]; then
  echo "[clean_asm_for_mca] 错误：输出路径与输入相同（$in）会覆盖原文件；请指定不同输出路径或用 - " >&2
  exit 2
fi

# 清洗规则（各模式共用一份，保证行为一致）
CLEANSED="$(mktemp)"
trap 'rm -f "$CLEANSED"' EXIT

run_sed() {
  sed -E \
    -e '/^[[:space:]]*\.(attribute|file|loc|size|type|ident|section|p2align|align|option|abicalls|nan|module|text|data|bss|globl|local|weak|hidden|protected|ent|end|frame|mask|fmask|set|gnu_attribute)([[:space:]]|$)/d' \
    -e '/^[[:space:]]*\.cfi_[a-z_]+/d' \
    -e 's#/\*([^*]|\*[^/])*\*/[[:space:]]*$#// cleansed#' \
    "$@" | awk 'NF' > "$CLEANSED"
}

if [[ "$in" == "-" ]]; then
  run_sed          # 从 stdin 读
else
  run_sed "$in"    # 从文件读（引号保护含空格路径）
fi

# 归位
case "$out" in
  -)  cat "$CLEANSED" ;;                 # 输出到 stdout（输入文件不动）
  *)  mv "$CLEANSED" "$out" ;;           # 输出到文件（trap 对已移走的文件无害）
esac
