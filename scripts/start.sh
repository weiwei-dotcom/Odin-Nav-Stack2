#!/usr/bin/env bash
# =============================================================================
# ONS2 Docker 启动脚本
#
# 用法：
#   bash scripts/start.sh                         # 按当前主机架构自动启动
#   bash scripts/start.sh x86                     # 本地 x86 compose 启动
#   bash scripts/start.sh arm64                   # 当前 arm64 主机本地启动（默认）
#   bash scripts/start.sh arm64 <机器人IP> [密码]  # SSH 到 arm64 机器人启动
#   bash scripts/start.sh arm64 local             # 当前 arm64 主机本地启动（显式写法）
#
# 说明：
#   - x86 使用 docker/docker-compose.ros2.yml
#   - arm64 使用 docker/docker-compose.ros2.arm64.yml
#   - 容器名统一为 odin-nav
#   - arm64 远程启动默认密码 123456，认证失败会提示输入（也可用第二个参数/
#     ROBOT_PASSWORD 覆盖）
# =============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REMOTE_USER="${REMOTE_USER:-ssr}"
REMOTE_ROOT="${REMOTE_ROOT:-/home/ssr/odin-test/Odin-Nav-Stack2}"
DEFAULT_PASSWORD="123456"
ASKPASS_FILE=""
cleanup() {
  if [[ -n "${ASKPASS_FILE}" ]]; then
    rm -f "${ASKPASS_FILE}"
  fi
  unset ROBOT_SSH_PASSWORD 2>/dev/null || true
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
用法:
  bash scripts/start.sh                         # 按当前主机架构自动选择
  bash scripts/start.sh x86                     # 本地 x86 启动
  bash scripts/start.sh arm64                   # 当前 arm64 主机本地启动（默认）
  bash scripts/start.sh arm64 <机器人IP> [密码]  # SSH 到机器人启动
  bash scripts/start.sh arm64 local             # 当前 arm64 主机本地启动（显式写法）

arm64 不传 IP/参数时默认本地启动；传 IP 时通过 SSH 远程启动。
arm64 远程启动默认用户 ssr，默认密码 123456；密码认证失败会提示重新输入。
可用环境变量覆盖：REMOTE_USER、REMOTE_ROOT、ROBOT_PASSWORD。
EOF
}

start_x86() {
  cd "${REPO_ROOT}"
  echo "[start] 启动 x86 容器: odin-nav"
  exec docker compose -f docker/docker-compose.ros2.yml \
    run --rm --name odin-nav odin-nav
}

start_arm64_local() {
  cd "${REPO_ROOT}"
  echo "[start] 启动 arm64 容器: odin-nav"
  exec docker compose -f docker/docker-compose.ros2.arm64.yml \
    run --rm --name odin-nav odin-nav
}

start_arm64_remote() {
  local ip="$1"
  local password="${2:-${ROBOT_PASSWORD:-${DEFAULT_PASSWORD}}}"
  local target="$ip"
  [[ "${target}" == *@* ]] || target="${REMOTE_USER}@${target}"

  command -v ssh >/dev/null 2>&1 || { echo "缺少命令: ssh" >&2; exit 1; }

  # 通过 SSH_ASKPASS 自动提供密码
  ASKPASS_FILE="$(mktemp)"
  cat > "${ASKPASS_FILE}" <<'ASKPASS'
#!/usr/bin/env bash
printf '%s\n' "${ROBOT_SSH_PASSWORD:-}"
ASKPASS
  chmod 700 "${ASKPASS_FILE}"
  export ROBOT_SSH_PASSWORD="${password}"
  export SSH_ASKPASS="${ASKPASS_FILE}"
  export SSH_ASKPASS_REQUIRE=force

  local ssh_opts=(
    -o ConnectTimeout=10
    -o StrictHostKeyChecking=accept-new
    -o PreferredAuthentications=password,keyboard-interactive
    -o PubkeyAuthentication=no
    -o NumberOfPasswordPrompts=1
  )
  local ssh_cmd=(ssh "${ssh_opts[@]}")

  echo "[start] 连接机器人: ${target}"
  if ! "${ssh_cmd[@]}" "${target}" true >/dev/null 2>&1; then
    echo "SSH 默认密码认证失败（或网络不可达）: ${target}" >&2
    if [[ -t 0 ]]; then
      local input_password=""
      read -rsp "请输入机器人 SSH 密码（直接回车退出）: " input_password || true
      echo
      [[ -n "${input_password}" ]] || exit 1
      export ROBOT_SSH_PASSWORD="${input_password}"
      if ! "${ssh_cmd[@]}" "${target}" true >/dev/null 2>&1; then
        echo "SSH 密码认证失败: ${target}" >&2
        exit 1
      fi
    else
      echo "非交互终端无法提示输入密码；请用: $0 arm64 <IP> <密码>" >&2
      exit 1
    fi
  fi

  local remote_root_q
  printf -v remote_root_q '%q' "${REMOTE_ROOT}"
  echo "[start] 在机器人上启动 arm64 容器: odin-nav"
  ssh -t "${ssh_opts[@]}" "${target}" \
    "cd ${remote_root_q} && docker compose -f docker/docker-compose.ros2.arm64.yml run --rm --name odin-nav odin-nav"
}

if [[ $# -gt 0 ]]; then
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    x86|amd64)
      start_x86
      ;;
    arm64|aarch64)
      if [[ $# -lt 2 || "$2" == "local" ]]; then
        start_arm64_local
      else
        start_arm64_remote "$2" "${3:-}"
      fi
      ;;
    *)
      echo "未知参数: $1" >&2
      usage
      exit 1
      ;;
  esac
else
  case "$(uname -m)" in
    x86_64|amd64)
      start_x86
      ;;
    aarch64|arm64)
      start_arm64_local
      ;;
    *)
      echo "不支持的架构: $(uname -m)" >&2
      usage
      exit 1
      ;;
  esac
fi
