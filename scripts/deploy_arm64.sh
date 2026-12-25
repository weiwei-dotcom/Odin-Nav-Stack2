#!/usr/bin/env bash
# =============================================================================
# 将本地已编译的 arm64 产物和运行文件同步到机器人
#
# 用法：
#   bash scripts/deploy_arm64.sh <机器人IP>
#   （默认 SSH 密码为 123456；认证失败时会提示重新输入密码）
#   也可用: bash scripts/deploy_arm64.sh <机器人IP> <其他密码>
#
# 编译需先单独执行：
#   bash scripts/build_arm64.sh
# =============================================================================

set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "用法: $0 <机器人IP> [SSH密码]" >&2
  echo "  示例: $0 192.168.10.150" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REMOTE_USER="${REMOTE_USER:-ssr}"
REMOTE_ROOT="${REMOTE_ROOT:-/home/ssr/odin-test/$(basename "${REPO_ROOT}")}"
TARGET="$1"
if [[ "${TARGET}" != *@* ]]; then
  TARGET="${REMOTE_USER}@${TARGET}"
fi
DEFAULT_PASSWORD="123456"
PASSWORD="${2:-${ROBOT_PASSWORD:-${DEFAULT_PASSWORD}}}"

IMAGE="odin-nav:jazzy-arm64"
BUILD_DIR="${REPO_ROOT}/ros2_ws/build_arm64"
INSTALL_DIR="${REPO_ROOT}/ros2_ws/install_arm64"
LOG_DIR="${REPO_ROOT}/ros2_ws/log_arm64"

if [[ ! -f "${INSTALL_DIR}/setup.bash" ]]; then
  echo "未找到 arm64 编译产物: ${INSTALL_DIR}/setup.bash" >&2
  echo "请先执行: bash scripts/build_arm64.sh" >&2
  exit 1
fi

ASKPASS_FILE=""
cleanup() {
  if [[ -n "${ASKPASS_FILE}" ]]; then
    rm -f "${ASKPASS_FILE}"
  fi
  unset ROBOT_SSH_PASSWORD 2>/dev/null || true
}
trap cleanup EXIT

if [[ -n "${PASSWORD}" ]]; then
  # 通过 SSH_ASKPASS 向 ssh/rsync 自动提供密码，无需 ssh-copy-id
  ASKPASS_FILE="$(mktemp)"
  cat > "${ASKPASS_FILE}" <<'ASKPASS'
#!/usr/bin/env bash
printf '%s\n' "${ROBOT_SSH_PASSWORD:-}"
ASKPASS
  chmod 700 "${ASKPASS_FILE}"
  export ROBOT_SSH_PASSWORD="${PASSWORD}"
  export SSH_ASKPASS="${ASKPASS_FILE}"
  export SSH_ASKPASS_REQUIRE=force
  SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
    -o PreferredAuthentications=password,keyboard-interactive \
    -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1)
  SSH_CMD=(ssh "${SSH_OPTS[@]}")
  RSYNC_RSH="ssh ${SSH_OPTS[*]}"
else
  SSH_CMD=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
  RSYNC_RSH="ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new"
fi

for cmd in rsync ssh; do
  command -v "${cmd}" >/dev/null 2>&1 || { echo "缺少命令: ${cmd}" >&2; exit 1; }
done

echo "[deploy] 目标机器人: ${TARGET}"
echo "[deploy] 远端项目目录: ${REMOTE_ROOT}"
if ! "${SSH_CMD[@]}" "${TARGET}" true >/dev/null 2>&1; then
  echo "SSH 默认密码认证失败（或网络不可达）: ${TARGET}" >&2
  if [[ -t 0 ]]; then
    INPUT_PASSWORD=""
    read -rsp "请输入机器人 SSH 密码（直接回车退出）: " INPUT_PASSWORD || true
    echo
    if [[ -z "${INPUT_PASSWORD}" ]]; then
      exit 1
    fi
    export ROBOT_SSH_PASSWORD="${INPUT_PASSWORD}"
    if ! "${SSH_CMD[@]}" "${TARGET}" true >/dev/null 2>&1; then
      echo "SSH 密码认证失败: ${TARGET}" >&2
      exit 1
    fi
  else
    echo "当前不是交互终端，无法提示输入密码；请用: $0 <机器人IP> <SSH密码>" >&2
    exit 1
  fi
fi

# -----------------------------------------------------------------------------
# 同步到机器人：install 产物 + 源码配置 + 地图 + 运行文件
# -----------------------------------------------------------------------------
echo "[deploy] 同步到 ${TARGET}:${REMOTE_ROOT} ..."
"${SSH_CMD[@]}" "${TARGET}" bash -s -- "${REMOTE_ROOT}" <<'REMOTE_MK'
set -euo pipefail
ROOT="$1"
mkdir -p \
  "$ROOT/NeuPAN" \
  "$ROOT/ros2_ws/src" \
  "$ROOT/ros2_ws/scripts" \
  "$ROOT/ros2_ws/install" \
  "$ROOT/scripts" \
  "$ROOT/robots" \
  "$ROOT/web_console" \
  "$ROOT/sru" \
  "$ROOT/perception" \
  "$ROOT/customer_file" \
  "$ROOT/docker/logs/ros2" \
  "$ROOT/docker/maps/pcd"

# 兼容旧版首次拷贝：远端 sru_nav/sru 可能是真实目录，需先移除才能同步为符号链接
if [[ -d "$ROOT/ros2_ws/src/sru_nav/sru" && ! -L "$ROOT/ros2_ws/src/sru_nav/sru" ]]; then
  echo "   清理远端历史目录: ros2_ws/src/sru_nav/sru"
  rm -rf "$ROOT/ros2_ws/src/sru_nav/sru"
fi
REMOTE_MK

# install 产物：删除远端旧文件，避免残留旧包
rsync -az --delete -e "${RSYNC_RSH}" \
  --exclude '__pycache__/' --exclude '*.pyc' --exclude '*.pyo' \
  "${INSTALL_DIR}/" \
  "${TARGET}:${REMOTE_ROOT}/ros2_ws/install/"

sync_dir() {
  local src="$1"
  local rel="$2"
  [[ -d "${src}" ]] || return 0
  echo "  同步 ${rel}/"
  rsync -az -e "${RSYNC_RSH}" \
    --exclude '__pycache__/' \
    --exclude '*.pyc' \
    --exclude '*.pyo' \
    --exclude '*.egg-info/' \
    --exclude '.pytest_cache/' \
    "${src}/" \
    "${TARGET}:${REMOTE_ROOT}/${rel}/"
}

# ros2_ws/src 包含 launch/config 以及 map_planner/maps 地图文件
sync_dir "${REPO_ROOT}/ros2_ws/src" "ros2_ws/src"
sync_dir "${REPO_ROOT}/ros2_ws/scripts" "ros2_ws/scripts"
sync_dir "${REPO_ROOT}/scripts" "scripts"
# 同步 Docker 配置/入口脚本，同时排除远端日志和点云目录
if [[ -d "${REPO_ROOT}/docker" ]]; then
  echo "  同步 docker/（配置）"
  rsync -az -e "${RSYNC_RSH}" \
    --exclude 'logs/' \
    --exclude 'maps/' \
    --exclude '__pycache__/' \
    --exclude '*.pyc' \
    "${REPO_ROOT}/docker/" \
    "${TARGET}:${REMOTE_ROOT}/docker/"
fi
sync_dir "${REPO_ROOT}/robots" "robots"
sync_dir "${REPO_ROOT}/NeuPAN" "NeuPAN"
sync_dir "${REPO_ROOT}/web_console" "web_console"
sync_dir "${REPO_ROOT}/sru" "sru"
sync_dir "${REPO_ROOT}/perception" "perception"
# Odin 重定位地图（<name>.bin）
sync_dir "${REPO_ROOT}/customer_file" "customer_file"

echo "[deploy] 完成。在机器人上启动："
echo "  cd ${REMOTE_ROOT}"
echo "  docker compose -f docker/docker-compose.ros2.arm64.yml run --rm --name odin-nav odin-nav"
