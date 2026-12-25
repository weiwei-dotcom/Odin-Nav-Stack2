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
