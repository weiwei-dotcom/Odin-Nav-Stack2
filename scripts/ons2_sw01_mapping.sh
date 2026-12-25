#!/usr/bin/env bash
# ONS2 SW01 ROS 2 online mapping: Odin SLAM mode + recorddata + pointcloud_saver.
# Deliberately does NOT start the navigation stack (no mission_manager / cmd_vel control).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ONS2_ROBOT="sw01"
SESSION="ons2_sw01"
LOG_DIR="${GO2_LOG_DIR:-${HOME}/go2_logs}"
mkdir -p "${LOG_DIR}"

source "${SCRIPT_DIR}/lib/ons2_lib.sh"

MAP_NAME="mymap"
RECORD_DATA=1
for arg in "$@"; do
  case "$arg" in
    --map=*) MAP_NAME="${arg#--map=}" ;;
    --no-recorddata) RECORD_DATA=0 ;;
    -h|--help)
      cat <<EOF
Usage: bash scripts/ons2_sw01_mapping.sh [OPTIONS]

Start ROS 2 mapping on SW01 without the navigation stack:
  - Odin driver in SLAM mode (custom_map_mode: 1)
  - ODIN raw-data recording (recorddata: 1) for XAI / MindCloud Studio
  - pointcloud_saver accumulating /odin1/cloud_slam into a PCD map
  - rosbridge / foxglove bridges for visualization

Options:
  --map=NAME        Output map name (default: mymap).
                    .bin -> customer_file/NAME.bin
                    .pcd -> maps/pcd/NAME.pcd
  --no-recorddata   Disable MindCloud .olx raw-data recording (recorddata: 0)
  -h, --help        Show this help
EOF
      exit 0
      ;;
    *) ons2_fail "Unknown argument: $arg (use --map=NAME, --no-recorddata or --help)" ;;
  esac
done

[[ "${MAP_NAME}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] \
  || ons2_fail "Invalid map name '${MAP_NAME}' (allowed: letters, digits, '_', '-', '.')"

ons2_source_ros2

ODIN_WAIT_SEC="${ODIN_WAIT_SEC:-180}"
ODIN_CONTROL_CONFIG="${REPO_ROOT}/ros2_ws/src/odin_ros_driver/config/control_command.yaml"
BIN_DIR="${REPO_ROOT}/customer_file"
PCD_DIR="${REPO_ROOT}/maps/pcd"
mkdir -p "${BIN_DIR}" "${PCD_DIR}"

ons2_prepare_odin_mapping_config "${ODIN_CONTROL_CONFIG}" "${MAP_NAME}" "${BIN_DIR}" "${RECORD_DATA}"

ons2_require_tmux
ons2_new_session "${SESSION}" odin

ENV_PREFIX="source /opt/ros/jazzy/setup.bash && source ${REPO_ROOT}/ros2_ws/install/setup.bash && export ROS_DOMAIN_ID=${ROS_DOMAIN_ID:-0} && export RMW_IMPLEMENTATION=${RMW_IMPLEMENTATION:-rmw_cyclonedds_cpp} && export PYTHONPATH=${REPO_ROOT}/scripts/lib:${PYTHONPATH:-}"

ODIN_LAUNCH="${REPO_ROOT}/ros2_ws/src/odin_ros_driver/launch_ROS2/odin1_ros2.launch.py"
[[ -f "${ODIN_LAUNCH}" ]] || ons2_fail "Odin launch not found: ${ODIN_LAUNCH}"
ODIN_PROC_PATTERN="odin_ros_driver|host_sdk_sample"
tmux send-keys -t "${SESSION}:odin" \
  "${ENV_PREFIX} && ros2 launch ${ODIN_LAUNCH} 2>&1 | tee ${LOG_DIR}/odin_mapping.log" C-m
ons2_log "w1 starting odin driver (SLAM mapping mode, recorddata=${RECORD_DATA})..."
sleep 8
pgrep -f "${ODIN_PROC_PATTERN}" >/dev/null || ons2_fail "odin driver process not found"

ons2_wait_window "${SESSION}" odin "Device ready and streams activated" "${ODIN_WAIT_SEC}" "Gate 1: Odin driver ready" "${ODIN_PROC_PATTERN}"
ons2_log "  No relocalization gate: mapping uses Odin SLAM mode"
ons2_wait_for "timeout 8 ros2 topic list --no-daemon" '/odin1/cloud_slam$' 30 "cloud_slam"

ons2_start_window "${SESSION}" pcd "${ENV_PREFIX} && ros2 launch pointcloud_saver pointcloud_saver.launch.py save_dir:=${PCD_DIR} 2>&1 | tee ${LOG_DIR}/pointcloud_saver.log"
ons2_log "w2 starting pointcloud_saver (PCD -> ${PCD_DIR})..."
ons2_wait_for "timeout 8 ros2 service list --no-daemon" '/pointcloud_saver/start_recording$' 30 "pointcloud_saver services"
ros2 service call /pointcloud_saver/start_recording std_srvs/srv/Trigger "{}" >/dev/null \
  || ons2_fail "failed to start pointcloud_saver recording"
ons2_log "  pointcloud_saver recording started"

ons2_start_window "${SESSION}" rosbridge "${ENV_PREFIX} && ros2 run rosbridge_server rosbridge_websocket --ros-args -p port:=9090 -p max_message_size:=100000000 2>&1 | tee ${LOG_DIR}/rosbridge.log"
ons2_start_window "${SESSION}" foxglove "${ENV_PREFIX} && ros2 run foxglove_bridge foxglove_bridge --ros-args -p port:=8765 -p send_buffer_limit:=200000000 2>&1 | tee ${LOG_DIR}/foxglove.log"

ons2_log "=================================================="
ons2_log "SW01 ROS 2 mapping started (navigation stack NOT started)"
ons2_log "  Map name      : ${MAP_NAME}"
ons2_log "  Odin mode     : SLAM (custom_map_mode: 1), recorddata=${RECORD_DATA}"
ons2_log "  Raw .olx data : ${REPO_ROOT}/ros2_ws/src/odin_ros_driver/recorddata/ (when recorddata=1)"
ons2_log "  Reloc .bin    : ${BIN_DIR}/${MAP_NAME}.bin (on /odin1/save_map)"
ons2_log "  PCD dir       : ${PCD_DIR}"
ons2_log "  Attach        : tmux attach -t ${SESSION}"
ons2_log "  Stop          : bash ${SCRIPT_DIR}/ons2_sw01_stop.sh"
ons2_log "  Save map (.pcd + .bin) in another terminal:"
ons2_log "    export ROS_DOMAIN_ID=${ROS_DOMAIN_ID:-0}"
ons2_log "    source /opt/ros/jazzy/setup.bash && source ${REPO_ROOT}/ros2_ws/install/setup.bash"
ons2_log "    ros2 service call /pointcloud_saver/stop_recording std_srvs/srv/Trigger '{}'"
ons2_log "    ros2 service call /pointcloud_saver/save_map pointcloud_saver/srv/SaveMap \"{filename: '${MAP_NAME}.pcd', voxel_size: 0.05, apply_statistical_filter: true}\""
ons2_log "    ros2 service call /odin1/save_map odin_ros_driver/srv/SaveMap '{value: 1}'"
ons2_log "  Then convert PCD to 2D navigation map:"
ons2_log "    python3 ${REPO_ROOT}/scripts/map_processing/pcd_to_pgm.py ${PCD_DIR}/${MAP_NAME}.pcd -o ${REPO_ROOT}/ros2_ws/src/map_planner/maps/${MAP_NAME} --lidar-height <sensor height>"
ons2_log "  Navigate with the new map:"
ons2_log "    bash ${SCRIPT_DIR}/ons2_sw01.sh --map=${MAP_NAME}"
ons2_log "=================================================="
