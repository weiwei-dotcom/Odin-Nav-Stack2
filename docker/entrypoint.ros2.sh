#!/usr/bin/env bash
# =============================================================================
# ONS2 — ROS2 Jazzy 容器入口脚本
#
# 用法：
#   docker run ... odin-nav:jazzy shell              # 进入交互 shell（已 source ROS2）
#   docker run ... odin-nav:jazzy bash scripts/ons2_sw01.sh --map=NAME
#   docker run ... odin-nav:jazzy ros2 launch ...
# =============================================================================
set -e

ROS_DISTRO="${ROS_DISTRO:-jazzy}"
export ROS_DOMAIN_ID="${ROS_DOMAIN_ID:-0}"
export RMW_IMPLEMENTATION="${RMW_IMPLEMENTATION:-rmw_cyclonedds_cpp}"
WS_DIR="/opt/odin/ros2_ws"

# Large point clouds are fragmented into hundreds of UDP datagrams per frame.
# The kernel default net.core.rmem_max (208 KiB on Orin) makes CycloneDDS drop
# fragments, which can stall BEST_EFFORT cloud subscribers. Raise the limit when
# the container is allowed to modify the host network namespace.
tune_udp_buffers() {
    local target="${ROS_UDP_BUF_BYTES:-16777216}" key path current
    [[ "${target}" =~ ^[0-9]+$ ]] || target=16777216
    for key in rmem_max wmem_max; do
        path="/proc/sys/net/core/${key}"
        [[ -w "${path}" ]] || continue
        current="$(cat "${path}" 2>/dev/null || echo 0)"
        if [[ "${current}" =~ ^[0-9]+$ ]] && (( current < target )); then
            if printf '%s\n' "${target}" > "${path}" 2>/dev/null; then
                echo "[entrypoint] net.core.${key}: ${current} -> ${target}"
            else
                echo "[entrypoint] WARN: cannot raise net.core.${key} (need privileged container)" >&2
            fi
        fi
    done
}
tune_udp_buffers

source "/opt/ros/${ROS_DISTRO}/setup.bash"
if [ -f "${WS_DIR}/install/setup.bash" ]; then
    source "${WS_DIR}/install/setup.bash"
fi
export PYTHONPATH="/opt/odin:/opt/odin/NeuPAN:${PYTHONPATH:-}"

mode="${1:-shell}"
if [ "${mode}" = "shell" ]; then
    exec /bin/bash -i
else
    exec "$@"
fi
