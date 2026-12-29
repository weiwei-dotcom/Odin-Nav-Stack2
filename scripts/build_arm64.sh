#!/usr/bin/env bash
# =============================================================================
# 编译 arm64 的 ros2_ws（x86 上交叉编译 / arm64 板子上原生编译）
#
# 用法：
#   bash scripts/build_arm64.sh
#
# 产物：
#   ros2_ws/install_arm64/
#   （在 arm64 板子上原生编译时，还会自动同步到 runtime 使用的 ros2_ws/install/）
#
# 说明：
#   - x86_64 宿主机：需要 qemu-aarch64 binfmt，使用 --platform linux/arm64 交叉编译
#   - arm64 宿主机（Jetson Orin 等）：直接原生编译，不需要 qemu
#   - x86 编译一次后，可多次执行 scripts/deploy_arm64.sh <机器人IP> 同步到多台机器人
#   - 镜像构建进度默认 BUILD_PROGRESS=auto（由 Docker 自动选择 tty/plain；可选 tty / quiet / plain）
# =============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="odin-nav:jazzy-arm64"
BUILD_DIR="${REPO_ROOT}/ros2_ws/build_arm64"
INSTALL_DIR="${REPO_ROOT}/ros2_ws/install_arm64"
LOG_DIR="${REPO_ROOT}/ros2_ws/log_arm64"
PROGRESS_MODE="${BUILD_PROGRESS:-}"

case "${PROGRESS_MODE}" in
  ""|auto|plain|tty|quiet) ;;
  *) echo "BUILD_PROGRESS 需为 auto/plain/tty/quiet（当前: ${PROGRESS_MODE}）" >&2; exit 1 ;;
esac

command -v docker >/dev/null 2>&1 || { echo "缺少命令: docker" >&2; exit 1; }

HOST_ARCH="$(uname -m)"
NATIVE_ARM64=0
case "${HOST_ARCH}" in
  aarch64|arm64)
    NATIVE_ARM64=1
    echo "[build] 宿主机为 ${HOST_ARCH}，使用原生编译（无需 qemu binfmt）"
    ;;
  x86_64|amd64)
    if [[ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
      echo "未检测到 arm64 binfmt（qemu-aarch64）。在 x86 上交叉编译需先执行：" >&2
      echo "  docker run --privileged --rm docker.m.daocloud.io/tonistiigi/binfmt --install arm64" >&2
      exit 1
    fi
    echo "[build] 宿主机为 ${HOST_ARCH}，使用 qemu 交叉编译 arm64"
    ;;
  *)
    echo "不支持的宿主机架构: ${HOST_ARCH}" >&2
    exit 1
    ;;
esac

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
  echo "[build] 构建 arm64 环境镜像（首次/依赖变化时较慢；进度输出 ${PROGRESS_MODE:-auto}，失败时会显示错误；BUILD_PROGRESS=plain 可看完整日志）..."
  BASE_IMAGE="${BASE_IMAGE:-docker.m.daocloud.io/library/ros:jazzy-ros-base}"
  USE_CN_MIRROR="${USE_CN_MIRROR:-true}"
  BUILD_RC=0
  PROGRESS_ARGS=()
  if [[ -n "${PROGRESS_MODE}" ]]; then
    PROGRESS_ARGS=(--progress="${PROGRESS_MODE}")
  fi
  if docker buildx version >/dev/null 2>&1; then
    docker buildx build "${PROGRESS_ARGS[@]}" \
      --platform linux/arm64 \
      -f "${REPO_ROOT}/docker/Dockerfile.jazzy.arm64" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
      --build-arg "USE_CN_MIRROR=${USE_CN_MIRROR}" \
      -t "${IMAGE}" \
      --load \
      "${REPO_ROOT}" || BUILD_RC=$?
  else
    DOCKER_BUILDKIT=1 docker build "${PROGRESS_ARGS[@]}" \
      --platform linux/arm64 \
      -f "${REPO_ROOT}/docker/Dockerfile.jazzy.arm64" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
      --build-arg "USE_CN_MIRROR=${USE_CN_MIRROR}" \
      -t "${IMAGE}" \
      "${REPO_ROOT}" || BUILD_RC=$?
  fi
  if [[ "${BUILD_RC}" -ne 0 ]]; then
    echo "环境镜像 ${IMAGE} 构建失败（退出码 ${BUILD_RC}）" >&2
    exit "${BUILD_RC}"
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
if [[ "${NATIVE_ARM64}" -eq 1 ]]; then
  echo "[build] 本机原生编译 ros2_ws (linux/arm64)..."
else
  echo "[build] 本地交叉编译 ros2_ws (linux/arm64)..."
fi
docker run --rm -t \
  --entrypoint /bin/bash \
  --platform linux/arm64 \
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

if [[ "${NATIVE_ARM64}" -eq 1 ]]; then
  # arm64 本机编译后 compose 挂载的是 ros2_ws/install，直接同步一份过去
  echo "[build] 同步编译产物到 ros2_ws/install（容器挂载路径）..."
  mkdir -p "${REPO_ROOT}/ros2_ws/install"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete "${INSTALL_DIR}/" "${REPO_ROOT}/ros2_ws/install/"
  else
    rm -rf "${REPO_ROOT}/ros2_ws/install"
    cp -a "${INSTALL_DIR}" "${REPO_ROOT}/ros2_ws/install"
  fi
fi

echo "[build] 完成，arm64 编译产物: ${INSTALL_DIR}"
if [[ "${NATIVE_ARM64}" -eq 1 ]]; then
  echo "[build] 在机器人本机启动容器："
  echo "  bash scripts/start.sh arm64 local --profile <型号> --map <地图名>"
else
  echo "[build] 部署到机器人："
  echo "  bash scripts/deploy_arm64.sh <机器人IP>"
fi
