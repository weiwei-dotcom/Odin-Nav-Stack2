#!/usr/bin/env bash
# =============================================================================
# 本地 x86 编译 ros2_ws 并准备运行环境镜像
#
# 用法：
#   bash scripts/build_x86.sh
#
# 产物：
#   ros2_ws/install/
#
# 本地没有可用的 x86 环境镜像时，会先自动构建 docker/Dockerfile.jazzy 镜像，
# 再自动启动编译容器执行 colcon build。
# =============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="odin-nav:jazzy"
BUILD_DIR="${REPO_ROOT}/ros2_ws/build"
INSTALL_DIR="${REPO_ROOT}/ros2_ws/install"
LOG_DIR="${REPO_ROOT}/ros2_ws/log"

command -v docker >/dev/null 2>&1 || { echo "缺少命令: docker" >&2; exit 1; }

image_is_usable() {
  docker image inspect "${IMAGE}" >/dev/null 2>&1 || return 1
  local arch label
  arch="$(docker image inspect --format '{{.Architecture}}' "${IMAGE}" 2>/dev/null || true)"
  label="$(docker image inspect --format '{{ index .Config.Labels "org.ons2.env_only" }}' "${IMAGE}" 2>/dev/null || true)"
  [[ "${arch}" == "amd64" && "${label}" == "true" ]]
}

if ! image_is_usable; then
  if docker image inspect "${IMAGE}" >/dev/null 2>&1; then
    echo "[build] 本地镜像 ${IMAGE} 不是 amd64 纯环境镜像，自动重建..."
  else
    echo "[build] 本地未找到镜像 ${IMAGE}，自动构建编译环境镜像..."
  fi
  echo "[build] 构建 x86 环境镜像（首次/依赖变化时较慢）..."
  BASE_IMAGE="${BASE_IMAGE:-docker.m.daocloud.io/library/ros:jazzy-ros-base}"
  USE_CN_MIRROR="${USE_CN_MIRROR:-true}"
  if docker buildx version >/dev/null 2>&1; then
    docker buildx build \
      --platform linux/amd64 \
      -f "${REPO_ROOT}/docker/Dockerfile.jazzy" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
      --build-arg "USE_CN_MIRROR=${USE_CN_MIRROR}" \
      -t "${IMAGE}" \
      --load \
      "${REPO_ROOT}"
  else
    DOCKER_BUILDKIT=1 docker build \
      --platform linux/amd64 \
      -f "${REPO_ROOT}/docker/Dockerfile.jazzy" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
      --build-arg "USE_CN_MIRROR=${USE_CN_MIRROR}" \
      -t "${IMAGE}" \
      "${REPO_ROOT}"
  fi
  if ! image_is_usable; then
    echo "环境镜像 ${IMAGE} 构建失败或不是 amd64 环境镜像" >&2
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
        --platform linux/amd64 \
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
echo "[build] 本地编译 ros2_ws (linux/amd64)..."
docker run --rm -t \
  --entrypoint /bin/bash \
  --platform linux/amd64 \
  --user "$(id -u):$(id -g)" \
  -e HOME=/tmp \
  -e PYTHONUNBUFFERED=1 \
  -e ROS_DOMAIN_ID=0 \
  -e PYTHONPATH=/opt/odin:/opt/odin/NeuPAN \
  -v "${REPO_ROOT}/NeuPAN:/opt/odin/NeuPAN:ro" \
  -v "${REPO_ROOT}/sru:/opt/odin/sru:ro" \
  -v "${REPO_ROOT}/ros2_ws/src:/opt/odin/ros2_ws/src:ro" \
  -v "${BUILD_DIR}:/opt/odin/ros2_ws/build" \
  -v "${INSTALL_DIR}:/opt/odin/ros2_ws/install" \
  -v "${LOG_DIR}:/opt/odin/ros2_ws/log" \
  "${IMAGE}" \
  -lc 'source /opt/ros/jazzy/setup.bash && cd /opt/odin/ros2_ws && colcon build --cmake-args -DBUILD_SYSTEM=ROS2 -DCMAKE_BUILD_TYPE=Release'

if [[ ! -f "${INSTALL_DIR}/setup.bash" ]]; then
  echo "编译完成后未找到 ${INSTALL_DIR}/setup.bash" >&2
  exit 1
fi

echo "[build] 完成，x86 编译产物: ${INSTALL_DIR}"
echo "[build] 启动 x86 容器："
echo "  docker compose -f docker/docker-compose.ros2.yml run --rm --name odin-nav odin-nav"
