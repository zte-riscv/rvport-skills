#!/usr/bin/env bash
# llvm_mca_env.sh — 幂等安装 llvm-mca（公网 LLVM 官方发布，单文件）。
#
# 用途：riscv-optimize 技能在开发机上获得 llvm-mca（要求 LLVM >= 22，
#       公版调度模型 sifive-p870 / sifive-p670 / spacemit-x60 等在 20.x 齐备；
#       RVV 1.0 与 Zvbb/Zvbc 等扩展的解析完整）。
#
# 用法（主 Agent 在分派 Analyzer 前调用一次；Analyzer 不调用本脚本）：
#   bash llvm_mca_env.sh
#
# 环境变量：
#   LLVM_MCA_VERSION   — 要下载的 LLVM 版本（默认 22.1.5，公版 release；与 SKILL.md 表格实测版本一致）
#   LLVM_MCA_URL       — 直接覆盖下载地址（私有镜像/离线包）
#   RISCV_ASSET_ROOT   — 共享资产根目录（与 riscv-migrate 同机制）；
#                        默认 <skill_root>/resources（技能自包含）
#
# 行为：
#   1. 按 uname -m 选择对应平台的 LLVM release 包（x86_64 / aarch64）
#   2. 只提取其中的 llvm-mca 单文件到 <资产根>/llvm-mca/bin/
#   3. 已存在则跳过下载（幂等）；flock 串行化防止并发安装竞态
#   4. 写 env.d 片段 + 生成 env.sh 聚合加载器（source env.sh 即得 PATH）
#
# 离线场景：手动把 llvm-mca 放到 <资产根>/llvm-mca/bin/llvm-mca 即可，
# 脚本检测到该文件存在会跳过下载。

set -euo pipefail

SKILL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ASSET_ROOT="${RISCV_ASSET_ROOT:-${SKILL_ROOT}/resources}"
MCA_BIN_DIR="${ASSET_ROOT}/llvm-mca/bin"
ENV_D="${SKILL_ROOT}/resources/env.d"
mkdir -p "${MCA_BIN_DIR}" "${ENV_D}"

log() { printf '[llvm-mca-env] %s\n' "$*"; }

LLVM_MCA_VERSION="${LLVM_MCA_VERSION:-22.1.5}"

# 环境片段与加载器内容（生成逻辑抽出：快路径与完整安装路径共用）
# 注意：RISCV_ASSET_ROOT 只共享 llvm-mca 二进制的落位目录；env.sh 聚合加载器
# 始终生成本技能 resources/ 下（只 source 本技能 env.d/*.sh），不聚合 migrate 的片段。
write_env_files() {
  mkdir -p "${ENV_D}"
  cat > "${ENV_D}/25-llvm-mca.sh" <<EOF
# 自动生成：llvm-mca 安装路径（由 llvm_mca_env.sh 写入，勿手改）
export PATH="${MCA_BIN_DIR}:\$PATH"
EOF
  cat > "${SKILL_ROOT}/resources/env.sh" <<'EOF'
# 自动生成：source 本文件即可加载 riscv-optimize 环境变量（llvm-mca 等）
# 用法: source "<skill_root>/resources/env.sh"
SKILL_RES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -d "${SKILL_RES}/env.d" ]]; then
  for f in "${SKILL_RES}/env.d"/*.sh; do
    [[ -f "${f}" ]] || continue
    # shellcheck disable=SC1090
    source "${f}"
  done
fi
EOF
}

# 目标文件已就绪则跳过下载（快路径仍补齐 env.sh/env.d，保证离线放置场景可用）
if [[ -x "${MCA_BIN_DIR}/llvm-mca" ]]; then
  log "llvm-mca 已存在：${MCA_BIN_DIR}/llvm-mca（跳过下载）"
  write_env_files
  "${MCA_BIN_DIR}/llvm-mca" --version | head -1 || true
  exit 0
fi

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { log "缺少命令：$1"; exit 1; }
}
require_cmd curl
require_cmd tar

# 并发保护：多进程同时触发安装时，flock 串行化；拿到锁后再查一次
# （前一进程可能刚装完），避免重复下载与 find/mv 竞态。
LOCK_FILE="${ASSET_ROOT}/llvm-mca/.install.lock"
mkdir -p "$(dirname "${LOCK_FILE}")"
exec 9>"${LOCK_FILE}"
flock 9

# 双重检查：持锁后再看目标是否已被并发实例装好
if [[ -x "${MCA_BIN_DIR}/llvm-mca" ]]; then
  log "llvm-mca 已由并发实例安装：${MCA_BIN_DIR}/llvm-mca（跳过）"
  "${MCA_BIN_DIR}/llvm-mca" --version | head -1 || true
  exit 0
fi

# 按宿主机架构选 LLVM 官方 release 包
platform_tar_from_uname() {
  case "$(uname -m)" in
    x86_64 | amd64)
      printf 'LLVM-%s-Linux-X64.tar.xz' "${LLVM_MCA_VERSION}"
      ;;
    aarch64 | arm64)
      printf 'LLVM-%s-Linux-ARM64.tar.xz' "${LLVM_MCA_VERSION}"
      ;;
    *)
      log "未识别的 CPU 架构 $(uname -m)；请手动下载 LLVM release 并把 llvm-mca 放到 ${MCA_BIN_DIR}/llvm-mca"
      exit 1
      ;;
  esac
}

download_url() {
  # 环境变量直接覆盖（私有镜像 / 预下载地址）
  if [[ -n "${LLVM_MCA_URL:-}" ]]; then
    printf '%s' "${LLVM_MCA_URL}"
    return 0
  fi
  # 公网 LLVM 官方 GitHub release（单文件提取自完整 release 包）
  local tar_name
  tar_name="$(platform_tar_from_uname)"
  printf 'https://github.com/llvm/llvm-project/releases/download/llvmorg-%s/%s' \
    "${LLVM_MCA_VERSION}" "${tar_name}"
}

URL="$(download_url)"
ARCHIVE="${ASSET_ROOT}/llvm-mca/$(basename "${URL}")"

log "下载 ${URL}"
curl -fSL --retry 3 -o "${ARCHIVE}" "${URL}"

# 只提取 llvm-mca 单文件（完整 release 包很大，避免整包解压）
log "提取 llvm-mca 单文件"
tar -xJf "${ARCHIVE}" -C "${MCA_BIN_DIR}" --strip-components=* \
  --wildcards '*/bin/llvm-mca' 2>/dev/null \
  || tar -xJf "${ARCHIVE}" -C "${MCA_BIN_DIR}" --wildcards '*/bin/llvm-mca'

# 归位：tar 提取产物可能在 MCA_BIN_DIR 下的子目录，统一移到 bin/ 根
found="$(find "${MCA_BIN_DIR}" -type f -name 'llvm-mca' | head -1)"
if [[ -n "${found}" && "${found}" != "${MCA_BIN_DIR}/llvm-mca" ]]; then
  mv "${found}" "${MCA_BIN_DIR}/llvm-mca"
fi
chmod +x "${MCA_BIN_DIR}/llvm-mca"
rm -f "${ARCHIVE}"

# 写 env.d 片段 + env.sh 聚合加载器（write_env_files）。注意：RISCV_ASSET_ROOT
# 只共享 llvm-mca 二进制落位目录；env.sh 加载器始终生成本技能 resources/ 下，
# 只 source 本技能 env.d/*.sh，不聚合 migrate 的片段（与函数定义处注释一致）。
write_env_files

log "安装完成："
"${MCA_BIN_DIR}/llvm-mca" --version | head -1
log "当前会话直接可用：${MCA_BIN_DIR}/llvm-mca；新 shell 执行 source ${SKILL_ROOT}/resources/env.sh"
