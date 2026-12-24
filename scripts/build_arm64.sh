#!/usr/bin/env bash
# =============================================================================
# 本地 x86 交叉编译 arm64 的 ros2_ws
#
# 用法：
#   bash scripts/build_arm64.sh
#
# 产物：
#   ros2_ws/install_arm64/
#
# 编译一次后，可多次执行 scripts/deploy_arm64.sh <机器人IP> 同步到多台机器人。
# =============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="odin-nav:jazzy-arm64"
BUILD_DIR="${REPO_ROOT}/ros2_ws/build_arm64"
INSTALL_DIR="${REPO_ROOT}/ros2_ws/install_arm64"
LOG_DIR="${REPO_ROOT}/ros2_ws/log_arm64"

command -v docker >/dev/null 2>&1 || { echo "缺少命令: docker" >&2; exit 1; }

if [[ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
  echo "未检测到 arm64 binfmt（qemu-aarch64）。请先执行：" >&2
  echo "  docker run --privileged --rm docker.m.daocloud.io/tonistiigi/binfmt --install arm64" >&2
  exit 1
fi

image_is_usable() {
  docker image inspect "${IMAGE}" >/dev/null 2>&1 || return 1
  local arch label
  arch="$(docker image inspect --format '{{.Architecture}}' "${IMAGE}" 2>/dev/null || true)"
  label="$(docker image inspect --format '{{ index .Config.Labels "org.ons2.env_only" }}' "${IMAGE}" 2>/dev/null || true)"
  [[ "${arch}" == "arm64" && "${label}" == "true" ]]
}

if ! image_is_usable; then
  if docker image inspect "${IMAGE}" >/dev/null 2>&1; then
    echo "[build] 本地镜像 ${IMAGE} 不是 arm64 纯环境镜像，自动重建..."
  else
    echo "[build] 本地未找到镜像 ${IMAGE}，自动构建编译环境镜像..."
  fi
  echo "[build] 构建 arm64 环境镜像（首次/依赖变化时较慢）..."
  BASE_IMAGE="${BASE_IMAGE:-docker.m.daocloud.io/library/ros:jazzy-ros-base}"
  USE_CN_MIRROR="${USE_CN_MIRROR:-true}"
  if docker buildx version >/dev/null 2>&1; then
    docker buildx build \
      --platform linux/arm64 \
      -f "${REPO_ROOT}/docker/Dockerfile.jazzy.arm64" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
      --build-arg "USE_CN_MIRROR=${USE_CN_MIRROR}" \
      -t "${IMAGE}" \
      --load \
      "${REPO_ROOT}"
  else
    DOCKER_BUILDKIT=1 docker build \
      --platform linux/arm64 \
      -f "${REPO_ROOT}/docker/Dockerfile.jazzy.arm64" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
      --build-arg "USE_CN_MIRROR=${USE_CN_MIRROR}" \
      -t "${IMAGE}" \
      "${REPO_ROOT}"
  fi
  if ! image_is_usable; then
    echo "环境镜像 ${IMAGE} 构建失败或不是 arm64 环境镜像" >&2
    exit 1
  fi
  echo "[build] 环境镜像构建完成，继续拉起编译容器..."
else
  echo "[build] 复用本地环境镜像: ${IMAGE}"
fi

mkdir -p "${BUILD_DIR}" "${INSTALL_DIR}" "${LOG_DIR}"

fix_ownership() {
  local d
  for d in "${BUILD_DIR}" "${INSTALL_DIR}" "${LOG_DIR}"; do
    if [[ -d "${d}" ]] && find "${d}" ! -uid "$(id -u)" -print -quit 2>/dev/null | grep -q .; then
      echo "[build] 检测到已有构建文件属主不是当前用户，先修正权限..."
      docker run --rm \
        --entrypoint /bin/bash \
        --platform linux/arm64 \
        -v "${BUILD_DIR}:/opt/odin/ros2_ws/build" \
        -v "${INSTALL_DIR}:/opt/odin/ros2_ws/install" \
        -v "${LOG_DIR}:/opt/odin/ros2_ws/log" \
        "${IMAGE}" \
        -lc "chown -R $(id -u):$(id -g) /opt/odin/ros2_ws/build /opt/odin/ros2_ws/install /opt/odin/ros2_ws/log"
      return 0
    fi
  done
}

fix_ownership
echo "[build] 本地交叉编译 ros2_ws (linux/arm64)..."
docker run --rm -t \
  --entrypoint /bin/bash \
  --platform linux/arm64 \
  --user "$(id -u):$(id -g)" \
  -e HOME=/tmp \
  -e PYTHONUNBUFFERED=1 \
  -e ROS_DOMAIN_ID=98 \
  -e PYTHONPATH=/opt/odin:/opt/odin/NeuPAN \
  -v "${REPO_ROOT}/NeuPAN:/opt/odin/NeuPAN:ro" \
  -v "${REPO_ROOT}/sru:/opt/odin/sru:ro" \
  -v "${REPO_ROOT}/ros2_ws/src:/opt/odin/ros2_ws/src:ro" \
  -v "${BUILD_DIR}:/opt/odin/ros2_ws/build" \
  -v "${INSTALL_DIR}:/opt/odin/ros2_ws/install" \
  -v "${LOG_DIR}:/opt/odin/ros2_ws/log" \
  "${IMAGE}" \
  -lc 'source /opt/ros/jazzy/setup.bash && cd /opt/odin/ros2_ws && colcon build --cmake-args -DBUILD_SYSTEM=ROS2'

if [[ ! -f "${INSTALL_DIR}/setup.bash" ]]; then
  echo "编译完成后未找到 ${INSTALL_DIR}/setup.bash" >&2
  exit 1
fi

echo "[build] 完成，arm64 编译产物: ${INSTALL_DIR}"
