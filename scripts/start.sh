#!/usr/bin/env bash
# =============================================================================
# ONS2 Docker 启动脚本
#
# 用法：
#   bash scripts/start.sh                                      # 按当前主机架构自动启动，进入容器 shell
#   bash scripts/start.sh x86                                  # 本地 x86 compose 启动
#   bash scripts/start.sh arm64                                # 当前 arm64 主机本地启动
#   bash scripts/start.sh arm64 <机器人IP> [密码]               # SSH 到 arm64 机器人启动
#   bash scripts/start.sh arm64 local                          # 当前 arm64 主机本地启动（显式）
#   bash scripts/start.sh arm64 <IP> --profile my_robot --map ons2map_1122_1113
#                                                              # 进入容器并自动运行 scripts/ons2_my_robot.sh
#
# 说明：
#   - x86 使用 docker/docker-compose.ros2.yml
#   - arm64 使用 docker/docker-compose.ros2.arm64.yml
#   - 容器名统一为 odin-nav
#   - arm64 远程启动默认密码 123456，认证失败会提示输入（也可用第二个参数/
#     ROBOT_PASSWORD 覆盖）
#   - 指定 --profile <型号> 时，容器内会执行 scripts/ons2_<型号>.sh，
#     脚本结束后保持交互 shell（不会因脚本退出而删除容器）
# =============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REMOTE_USER="${REMOTE_USER:-ssr}"
REMOTE_ROOT="${REMOTE_ROOT:-/home/ssr/odin-test/Odin-Nav-Stack2}"
DEFAULT_PASSWORD="123456"
PROFILE="${ONS2_PROFILE:-${ONS2_STACK_PROFILE:-}}"
MAP_NAME=""
PASSWORD=""
ONS2_ARGS=()
INNER_CMD=""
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
  bash scripts/start.sh [x86|arm64] [目标] [选项] [-- <透传给 ons2 脚本的参数>...]

架构与目标:
  x86                              本地 x86 启动（docker/docker-compose.ros2.yml）
  arm64                            本地 arm64 启动（默认）
  arm64 local                      本地 arm64 启动（显式写法）
  arm64 <机器人IP>                  通过 SSH 在机器人上启动
  省略架构时按当前主机架构自动选择

选项:
  --profile <型号>, --robot <型号>  进入容器后启动 scripts/ons2_<型号>.sh
                                   也可用环境变量 ONS2_PROFILE / ONS2_STACK_PROFILE 设置
  --map <地图名>                    传给 ons2 脚本 --map=<地图名>（需同时指定 --profile）
  --password <密码>                 远程 SSH 密码（或位置参数、ROBOT_PASSWORD）
  -h, --help                       显示帮助
  其它 --xxx 参数                    原样透传给 ons2 脚本（如 --navigation-mode=escape、
                                   --mock-odin、--skip-reloc）

示例:
  bash scripts/start.sh arm64 192.168.10.150 --profile my_robot --map ons2map_1122_1113
  bash scripts/start.sh arm64 192.168.10.150 my_robot --map ons2map_1122_1113
  bash scripts/start.sh arm64 local --profile sw01 --map site_a
  bash scripts/start.sh arm64 192.168.10.150            # 仅进入容器交互 shell

不指定 --profile 时保持原行为：只进入容器交互 shell。
arm64 远程启动默认用户 ssr，默认密码 123456；密码认证失败会提示重新输入。
可用环境变量覆盖：REMOTE_USER、REMOTE_ROOT、ROBOT_PASSWORD、ONS2_PROFILE。
EOF
}

die() {
  echo "[start] $*" >&2
  exit 1
}

# 构建容器内要执行的命令（指定了 --profile 时）
build_inner_cmd() {
  INNER_CMD=""
  [[ -n "${PROFILE}" ]] || return 0
  local script="${REPO_ROOT}/scripts/ons2_${PROFILE}.sh"
  [[ -f "${script}" ]] || die "未找到型号启动脚本: scripts/ons2_${PROFILE}.sh"
  if [[ ! -f "${REPO_ROOT}/robots/${PROFILE}/robot.yaml" ]]; then
    echo "[start] 提示: robots/${PROFILE}/robot.yaml 不存在，仅按 scripts/ons2_${PROFILE}.sh 启动" >&2
  fi
  local cmd="bash $(printf '%q' "scripts/ons2_${PROFILE}.sh")"
  if [[ -n "${MAP_NAME}" ]]; then
    cmd+=" $(printf '%q' "--map=${MAP_NAME}")"
  fi
  local arg
  for arg in "${ONS2_ARGS[@]}"; do
    cmd+=" $(printf '%q' "${arg}")"
  done
  echo "[start] 容器内启动: ${cmd}"
  # ons2 脚本拉起 tmux 后就会退出；保持容器存活并进入交互 shell
  INNER_CMD="${cmd}; rc=\$?; echo \"[start] ons2_${PROFILE}.sh 已结束 (rc=\$rc)，进入交互 shell\"; exec bash -i"
}

run_compose_local() {
  local compose_file="$1"
  cd "${REPO_ROOT}"
  if [[ -n "${INNER_CMD}" ]]; then
    exec docker compose -f "${compose_file}" run --rm --name odin-nav odin-nav \
      bash -c "${INNER_CMD}"
  fi
  exec docker compose -f "${compose_file}" run --rm --name odin-nav odin-nav
}

start_x86() {
  echo "[start] 启动 x86 容器: odin-nav"
  run_compose_local docker/docker-compose.ros2.yml
}

start_arm64_local() {
  echo "[start] 启动 arm64 容器: odin-nav"
  run_compose_local docker/docker-compose.ros2.arm64.yml
}

start_arm64_remote() {
  local ip="$1"
  local password="${PASSWORD:-${ROBOT_PASSWORD:-${DEFAULT_PASSWORD}}}"
  local target="$ip"
  [[ "${target}" == *@* ]] || target="${REMOTE_USER}@${target}"

  command -v ssh >/dev/null 2>&1 || die "缺少命令: ssh"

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
  local -a remote_cmd=(docker compose
    -f docker/docker-compose.ros2.arm64.yml run --rm --name odin-nav odin-nav)
  if [[ -n "${INNER_CMD}" ]]; then
    remote_cmd+=(bash -c "${INNER_CMD}")
  fi
  local remote_args="" part
  for part in "${remote_cmd[@]}"; do
    remote_args+=" $(printf '%q' "${part}")"
  done
  echo "[start] 在机器人上启动 arm64 容器: odin-nav"
  ssh -t "${ssh_opts[@]}" "${target}" "cd ${remote_root_q} &&${remote_args}"
}

# -----------------------------------------------------------------------------
# 参数解析
# -----------------------------------------------------------------------------
ARCH=""
TARGET=""
if [[ $# -gt 0 && "$1" != -* ]]; then
  case "$1" in
    x86|amd64) ARCH="x86"; shift ;;
    arm64|aarch64) ARCH="arm64"; shift ;;
    *) die "未知参数: $1" ;;
  esac
fi
if [[ -z "${ARCH}" ]]; then
  case "$(uname -m)" in
    x86_64|amd64) ARCH="x86" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) die "不支持的架构: $(uname -m)" ;;
  esac
fi
if [[ "${ARCH}" == "arm64" && $# -gt 0 && "$1" != -* ]]; then
  if [[ "$1" == "local" ]]; then
    shift
  else
    TARGET="$1"
    shift
  fi
fi
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --profile|--robot)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      PROFILE="$2"
      shift 2
      ;;
    --profile=*|--robot=*)
      PROFILE="${1#*=}"
      shift
      ;;
    --map)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      MAP_NAME="$2"
      shift 2
      ;;
    --map=*)
      MAP_NAME="${1#*=}"
      shift
      ;;
    --password)
      [[ $# -ge 2 ]] || die "选项 $1 缺少参数"
      PASSWORD="$2"
      shift 2
      ;;
    --password=*)
      PASSWORD="${1#*=}"
      shift
      ;;
    --)
      shift
      ONS2_ARGS+=("$@")
      break
      ;;
    --*)
      ONS2_ARGS+=("$1")
      shift
      ;;
    *)
      if [[ -z "${PROFILE}" && -f "${REPO_ROOT}/robots/${1}/robot.yaml" ]]; then
        PROFILE="$1"
      elif [[ -z "${PASSWORD}" ]]; then
        PASSWORD="$1"
      else
        ONS2_ARGS+=("$1")
      fi
      shift
      ;;
  esac
done

if [[ -n "${MAP_NAME}" && -z "${PROFILE}" ]]; then
  die "--map 需要同时指定 --profile <型号>"
fi
build_inner_cmd

case "${ARCH}" in
  x86) start_x86 ;;
  arm64)
    if [[ -z "${TARGET}" ]]; then
      start_arm64_local
    else
      start_arm64_remote "${TARGET}"
    fi
    ;;
esac
