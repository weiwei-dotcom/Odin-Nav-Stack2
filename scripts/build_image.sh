#!/usr/bin/env bash
# =============================================================================
# 构建 ONS2 运行环境 Docker 镜像
#
# 用法：
#   bash scripts/build_image.sh [x86|arm64|all] [选项]
#
# 说明：
#   - x86   -> docker/Dockerfile.jazzy，镜像 odin-nav:jazzy，platform linux/amd64
#   - arm64 -> docker/Dockerfile.jazzy.arm64，镜像 odin-nav:jazzy-arm64，platform linux/arm64
#   - 不传架构时按当前主机架构选择
#   - 只构建“纯环境镜像”（ROS 2 + 依赖），不编译 ros2_ws；编译用 build_x86.sh / build_arm64.sh
#   - 在 x86 主机上交叉构建 arm64 需要 binfmt/qemu-aarch64：
#       docker run --privileged --rm docker.m.daocloud.io/tonistiigi/binfmt --install arm64
#
# 选项：
#   --no-cache                     不使用 Docker 构建缓存
#   --progress <mode>             构建进度：auto（默认，Docker 自动选择 tty/plain）/ tty / quiet / plain
#   --tag <tag>                    覆盖镜像标签（仅构建单个架构时可用）
#   --base-image <image>           基础镜像（默认 docker.m.daocloud.io/library/ros:jazzy-ros-base）
#   --no-cn-mirror                 USE_CN_MIRROR=false（不使用国内镜像源）
#   --cn-mirror                    USE_CN_MIRROR=true（默认）
#   --torch-package <spec>         arm64：torch 包（默认 torch，可写 torch==x.y.z）
#   --torch-index-url <url>        arm64：torch wheel 源（如 Jetson GPU 源）
#   --torch-extra-index-url <url>  arm64：torch 附加源
#   -h, --help                     显示帮助
#
# 也可用环境变量覆盖：BASE_IMAGE、USE_CN_MIRROR、TORCH_PACKAGE、
# TORCH_INDEX_URL、TORCH_EXTRA_INDEX_URL、BUILD_PROGRESS。
# =============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

BASE_IMAGE="${BASE_IMAGE:-docker.m.daocloud.io/library/ros:jazzy-ros-base}"
USE_CN_MIRROR="${USE_CN_MIRROR:-true}"
TORCH_PACKAGE="${TORCH_PACKAGE:-torch}"
TORCH_INDEX_URL="${TORCH_INDEX_URL:-}"
TORCH_EXTRA_INDEX_URL="${TORCH_EXTRA_INDEX_URL:-}"
PROGRESS_MODE="${BUILD_PROGRESS:-}"
TAG=""
NO_CACHE=0
TARGET_ARCH=""

die() {
  echo "[build_image] $*" >&2
  exit 1
}

usage() {
  awk 'NR > 1 {
    if ($0 !~ /^#/) exit
    line = $0
    sub(/^# ?/, "", line)
    if (line !~ /^=+$/) print line
  }' "${BASH_SOURCE[0]}"
}

command -v docker >/dev/null 2>&1 || die "缺少命令: docker"

if [[ $# -gt 0 ]]; then
  case "$1" in
    x86|amd64|arm64|aarch64|all) TARGET_ARCH="$1"; shift ;;
  esac
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --no-cache)
      NO_CACHE=1
      shift
      ;;
    --progress)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      PROGRESS_MODE="$2"
      shift 2
      ;;
    --progress=*)
      PROGRESS_MODE="${1#*=}"
      shift
      ;;
    --tag)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      TAG="$2"
      shift 2
      ;;
    --tag=*)
      TAG="${1#*=}"
      shift
      ;;
    --base-image)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      BASE_IMAGE="$2"
      shift 2
      ;;
    --base-image=*)
      BASE_IMAGE="${1#*=}"
      shift
      ;;
    --no-cn-mirror)
      USE_CN_MIRROR=false
      shift
      ;;
    --cn-mirror)
      USE_CN_MIRROR=true
      shift
      ;;
    --torch-package)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      TORCH_PACKAGE="$2"
      shift 2
      ;;
    --torch-package=*)
      TORCH_PACKAGE="${1#*=}"
      shift
      ;;
    --torch-index-url)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      TORCH_INDEX_URL="$2"
      shift 2
      ;;
    --torch-index-url=*)
      TORCH_INDEX_URL="${1#*=}"
      shift
      ;;
    --torch-extra-index-url)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      TORCH_EXTRA_INDEX_URL="$2"
      shift 2
      ;;
    --torch-extra-index-url=*)
      TORCH_EXTRA_INDEX_URL="${1#*=}"
      shift
      ;;
    *)
      die "未知参数: $1（用 --help 查看用法）"
      ;;
  esac
done

if [[ -z "${TARGET_ARCH}" ]]; then
  case "$(uname -m)" in
    x86_64|amd64) TARGET_ARCH="x86" ;;
    aarch64|arm64) TARGET_ARCH="arm64" ;;
    *) die "不支持的宿主机架构: $(uname -m)" ;;
  esac
fi

if [[ "${TARGET_ARCH}" == "all" && -n "${TAG}" ]]; then
  die "--tag 只能在构建单个架构时使用"
fi

case "${USE_CN_MIRROR}" in
  true|false|1|0) ;;
  *) die "USE_CN_MIRROR 需为 true/false（当前: ${USE_CN_MIRROR}）" ;;
esac

case "${PROGRESS_MODE}" in
  ""|auto|plain|tty|quiet) ;;
  *) die "progress 需为 auto/plain/tty/quiet（当前: ${PROGRESS_MODE}）" ;;
esac

host_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "x86" ;;
    aarch64|arm64) echo "arm64" ;;
    *) echo "unknown" ;;
  esac
}

build_one() {
  local kind="$1"
  local platform dockerfile tag expect_arch
  case "${kind}" in
    x86)
      platform="linux/amd64"
      dockerfile="docker/Dockerfile.jazzy"
      tag="${TAG:-odin-nav:jazzy}"
      expect_arch="amd64"
      ;;
    arm64)
      platform="linux/arm64"
      dockerfile="docker/Dockerfile.jazzy.arm64"
      tag="${TAG:-odin-nav:jazzy-arm64}"
      expect_arch="arm64"
      if [[ "$(host_arch)" != "arm64" && ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
        die "在非 arm64 主机构建 arm64 镜像需要 qemu binfmt，请先执行：
  docker run --privileged --rm docker.m.daocloud.io/tonistiigi/binfmt --install arm64"
      fi
      ;;
    *)
      die "未知架构: ${kind}"
      ;;
  esac

  [[ -f "${REPO_ROOT}/${dockerfile}" ]] || die "找不到 Dockerfile: ${dockerfile}"

  local -a args=(
    --platform "${platform}"
    -f "${REPO_ROOT}/${dockerfile}"
    --build-arg "BASE_IMAGE=${BASE_IMAGE}"
    --build-arg "USE_CN_MIRROR=${USE_CN_MIRROR}"
  )
  if [[ "${kind}" == "arm64" ]]; then
    args+=(--build-arg "TORCH_PACKAGE=${TORCH_PACKAGE}")
    if [[ -n "${TORCH_INDEX_URL}" ]]; then
      args+=(--build-arg "TORCH_INDEX_URL=${TORCH_INDEX_URL}")
    fi
    if [[ -n "${TORCH_EXTRA_INDEX_URL}" ]]; then
      args+=(--build-arg "TORCH_EXTRA_INDEX_URL=${TORCH_EXTRA_INDEX_URL}")
    fi
  fi
  if [[ "${NO_CACHE}" -eq 1 ]]; then
    args+=(--no-cache)
  fi
  args+=(-t "${tag}")

  echo "[build_image] ============================================================"
  echo "[build_image] 构建 ${kind} 环境镜像: ${tag}"
  echo "[build_image] Dockerfile: ${dockerfile}"
  echo "[build_image] platform=${platform} BASE_IMAGE=${BASE_IMAGE} USE_CN_MIRROR=${USE_CN_MIRROR}"
  if [[ "${kind}" == "arm64" ]]; then
    echo "[build_image] TORCH_PACKAGE=${TORCH_PACKAGE}${TORCH_INDEX_URL:+ TORCH_INDEX_URL=${TORCH_INDEX_URL}}${TORCH_EXTRA_INDEX_URL:+ TORCH_EXTRA_INDEX_URL=${TORCH_EXTRA_INDEX_URL}}"
    if [[ "$(host_arch)" != "arm64" ]]; then
      echo "[build_image] 提示: 在 x86 上交叉构建 arm64 走 qemu 模拟，依赖装包/编译较慢（可能十几分钟），请耐心等待"
    fi
  fi

  local build_rc=0
  local -a progress_args=()
  if [[ -n "${PROGRESS_MODE}" ]]; then
    progress_args=(--progress="${PROGRESS_MODE}")
  fi
  if docker buildx version >/dev/null 2>&1; then
    docker buildx build "${progress_args[@]}" "${args[@]}" --load "${REPO_ROOT}" || build_rc=$?
  else
    DOCKER_BUILDKIT=1 docker build "${progress_args[@]}" "${args[@]}" "${REPO_ROOT}" || build_rc=$?
  fi
  if [[ "${build_rc}" -ne 0 ]]; then
    die "构建 ${tag} 失败（退出码 ${build_rc}）"
  fi

  local arch
  arch="$(docker image inspect --format '{{.Architecture}}' "${tag}" 2>/dev/null || true)"
  if [[ "${arch}" != "${expect_arch}" ]]; then
    die "镜像 ${tag} 构建失败或架构不符（期望 ${expect_arch}，实际 ${arch:-未知}）"
  fi
  echo "[build_image] 完成: ${tag}"
  docker image inspect --format '  镜像ID: {{.Id}} | 架构: {{.Architecture}} | 大小: {{.Size}} bytes' "${tag}" 2>/dev/null || true
}

if [[ "${TARGET_ARCH}" == "all" ]]; then
  build_one x86
  build_one arm64
else
  case "${TARGET_ARCH}" in
    x86|amd64) build_one x86 ;;
    arm64|aarch64) build_one arm64 ;;
  esac
fi

echo "[build_image] ============================================================"
if [[ "${TARGET_ARCH}" == "x86" || "${TARGET_ARCH}" == "amd64" || "${TARGET_ARCH}" == "all" ]]; then
  echo "[build_image] x86 后续步骤："
  echo "  bash scripts/build_x86.sh          # 编译 ros2_ws 到 ros2_ws/install"
  echo "  bash scripts/start.sh x86          # 启动容器"
fi
if [[ "${TARGET_ARCH}" == "arm64" || "${TARGET_ARCH}" == "aarch64" || "${TARGET_ARCH}" == "all" ]]; then
  echo "[build_image] arm64 后续步骤："
  if [[ "$(host_arch)" == "arm64" ]]; then
    echo "  bash scripts/build_arm64.sh        # 本机编译 ros2_ws 到 ros2_ws/install_arm64"
    echo "  bash scripts/start.sh arm64 local  # 启动容器"
  else
    echo "  bash scripts/build_arm64.sh        # x86 交叉编译 ros2_ws 到 ros2_ws/install_arm64"
    echo "  docker save ${TAG:-odin-nav:jazzy-arm64} | gzip -1 | ssh ssr@<机器人IP> 'gunzip | docker load'"
    echo "  bash scripts/deploy_arm64.sh <机器人IP>"
  fi
fi
