# ONS2 ROS 2 业务对接学习方案

本文面向只了解启动脚本、但尚未熟悉 ROS 2 接口的开发者，按“先看懂现有系统 → 在运行中确认接口 → 写最小客户端 → 再做业务对接”的顺序，给出可执行的 ONS2 业务对接入门方案。

> 目标：把 `scripts/ons2_*.sh` 当作启动器，通过 ROS 2 接口与导航栈交互，而不是修改启动脚本来实现业务逻辑。

---

## 一、先建立整体模型

ONS2 的启动脚本本质上完成以下工作：

1. 启动 Odin 驱动；
2. 等待 Odin 就绪、重定位成功；
3. 启动地图服务器；
4. 启动 `ons2_bringup`（感知、地图、全局规划、局部规划、底盘桥）；
5. 启动 `mission_manager`、`atomic_move`、rosbridge、Foxglove、健康监控等。

真正对外提供导航能力的是 ROS 2 节点，重点接口如下：

```text
外部业务系统
    │
    ├── /waypoint_manager/start_mission  (Service)
    ├── /waypoint_manager/pause|resume|cancel|return_home|reset (Service)
    ├── /waypoint_manager/status         (Topic, MissionStatus)
    └── /waypoint_manager/mission_feedback (Topic, MissionEvent)
              │
              ▼
      mission_manager
        ├── /map_planner/plan      全局路径规划
        ├── /neupan/nav_path       局部路径跟踪 Action
        ├── /atomic_move/align     末端朝向对齐
        └── /cmd_vel              底盘速度输出
```

**外部业务系统不应该直接发布 `/cmd_vel`，也不应该绕过 `mission_manager` 直接控制 `/neupan/nav_path`。** 正常业务只需要调用任务服务和订阅状态/事件。

---

## 二、先读这几个文件，不要一开始看全部 C++

建议按下面顺序阅读，先看“入口”和“接口定义”：

1. `docs/architecture/MODULE_DATAFLOW.md`
   - 了解节点数据流、模块输入输出。
2. `docs/usage/01_quick_start.zh-CN.md` 的 §4
   - 了解如何发送任务、交互控制台用法。
3. `scripts/ons2_my_robot.sh`
   - 了解启动顺序：Odin → Gate 1 → Gate 2 → map_server → bringup → mission_manager → atomic → health。
4. `scripts/lib/ons2_lib.sh`
   - 了解 `ons2_wait_window`、`ons2_wait_for` 等就绪闸门逻辑。
5. `ros2_ws/scripts/test_nav_control_ros2.py`
   - **最好的对接参考客户端**：列出了所有对外服务名、状态话题、事件、暂停/恢复/取消/返航/重置调用方式。
6. `ros2_ws/scripts/waypoint_goal_bridge.py`
   - 了解 `/waypoint/goal` 队列桥的工作方式；业务一般不需要走它，但它能帮助理解临时任务/队列关系。
7. `ros2_ws/src/nav_interfaces/msg/*.msg`、`srv/*.srv`、`action/*.action`
   - 业务接口的数据结构定义。
8. `ros2_ws/src/mission_manager/launch/mission_manager.launch.py`
   - 了解 `mission_manager` 如何配置各接口名、默认参数和动态目标模式。
9. `ros2_ws/src/atomic_move/srv/*.srv`、`map_planner` 服务
   - 调试/预检查接口，后面再了解即可。

关键文件路径：

```text
ros2_ws/src/nav_interfaces/
  msg/Waypoint.msg
  msg/MissionStatus.msg
  msg/MissionEvent.msg
  msg/OperatorCommand.msg
  srv/StartMission.srv
  srv/PlanPath.srv
  srv/ValidatePath.srv
  srv/PlanSequence.srv
  action/NavPath.action
  action/Nav.action

ros2_ws/src/atomic_move/srv/
  Move.srv
  Turn.srv
  AlignTo.srv
```

---

## 三、阶段化学习与执行步骤

### 阶段 0：确认运行环境与 ROS 2 域

进入机器人容器后，统一执行：

```bash
source /opt/ros/jazzy/setup.bash
source /opt/odin/ros2_ws/install/setup.bash
export ROS_DOMAIN_ID=98
```

如果外部 ROS 2 节点运行在别的容器或电脑上，也必须满足：

- 使用相同的 `ROS_DOMAIN_ID=98`；
- 能互相 DDS 发现（同一局域网、host 网络或正确配置 DDS）；
- 使用相同的消息接口包 `nav_interfaces`。

否则会出现“节点都在，但话题/服务列表为空”的问题。

---

### 阶段 1：先用 mock 模式跑起来，不要先接硬件

在容器里启动一个不依赖 Odin 的测试栈：

```bash
cd /opt/odin
bash scripts/ons2_my_robot.sh --map=empty --mock-odin --skip-reloc
```

确认脚本正常走完并打印：

```text
MY_ROBOT stack started
```

查看 tmux：

```bash
tmux ls
tmux attach -t ons2_my_robot
```

重点窗口：

- `odin`：传感器/驱动日志；
- `map_server`：地图加载；
- `my_robot`：bringup 和规划节点；
- `mission`：`mission_manager`；
- `atomic`：原子移动；
- `control`：交互控制台；
- `health`：系统健康监控。

退出 tmux 时用 `Ctrl-b` 然后 `d`，不要直接把容器退出。

---

### 阶段 2：把运行时接口完整打印一遍

这是学习接口最重要的一步。在容器内执行：

```bash
ros2 node list
ros2 topic list -t
ros2 service list -t | sort
ros2 action list -t
ros2 param list mission_manager
```

建议保存成文件，方便后续对接：

```bash
mkdir -p /tmp/ons2_interface_snapshot
ros2 node list > /tmp/ons2_interface_snapshot/nodes.txt
ros2 topic list -t > /tmp/ons2_interface_snapshot/topics.txt
ros2 service list -t > /tmp/ons2_interface_snapshot/services.txt
ros2 action list -t > /tmp/ons2_interface_snapshot/actions.txt
```

重点确认这些对象是否存在：

```bash
ros2 service type /waypoint_manager/start_mission
ros2 service type /waypoint_manager/cancel
ros2 action type /neupan/nav_path
ros2 topic type /waypoint_manager/status
ros2 topic type /waypoint_manager/mission_feedback
```

查看消息/服务定义：

```bash
ros2 interface show nav_interfaces/srv/StartMission
ros2 interface show nav_interfaces/msg/Waypoint
ros2 interface show nav_interfaces/msg/MissionStatus
ros2 interface show nav_interfaces/msg/MissionEvent
ros2 interface show std_srvs/srv/Trigger
ros2 interface show atomic_move/srv/Move
ros2 interface show atomic_move/srv/Turn
ros2 interface show atomic_move/srv/AlignTo
```

---

### 阶段 3：先做只读监控，不发送运动命令

#### 3.1 监听任务状态

`MissionStatus` 是 latched/transient-local 风格的发布，建议明确 QoS：

```bash
ros2 topic echo /waypoint_manager/status \
  --once \
  --qos-durability transient_local \
  --qos-reliability reliable
```

正常情况下会看到类似字段：

```text
state: IDLE
mission_id: ...
current_waypoint_idx: ...
total_waypoints: ...
current_target: ...
distance_to_target_m: ...
progress_percent: ...
```

#### 3.2 监听任务事件

```bash
ros2 topic echo /waypoint_manager/mission_feedback
```

`MissionEvent` 字段包括：

- `event`
- `waypoint_idx`
- `waypoint_name`
- `timestamp`
- `message`

#### 3.3 检查系统健康

```bash
ros2 topic echo /waypoint_manager/system_health --once
```

`node_health_monitor.py` 发布的是 JSON 字符串，包含：

- `all_ok`
- 各节点状态；
- `safety` 安全门状态。

同时检查关键话题：

```bash
ros2 topic hz /odin1/odometry
ros2 topic hz /scan_360
ros2 node list | grep -E 'mission_manager|map_planner|atomic_move|neupan'
```

以及 TF：

```bash
ros2 run tf2_ros tf2_echo map base_link
```

TF 应能看到 `map -> odom -> ... -> base_link`。

#### 3.4 判断是否可以发任务

只有同时满足以下条件才适合发送业务任务：

1. `/waypoint_manager/status` 已收到；
2. `state` 为 `IDLE`，不是 `NAVIGATING/PAUSED/FAILED/CANCELLED`；
3. 地图 `map_server` 已启动；
4. Odin/重定位闸门已完成；
5. `map_planner`、`neupan`、`atomic_move` 节点在线；
6. `/waypoint_manager/system_health` 的 `all_ok` 为 `true`（启动初期可能有短暂预热窗口）。

---

### 阶段 4：用命令行完成一次最简单的任务

不要一开始就写业务系统，先用 ROS 2 CLI 验证接口。

#### 4.1 发送一个航点

坐标必须在 `map` 坐标系下，`yaw` 使用弧度：

```bash
ros2 service call /waypoint_manager/start_mission \
  nav_interfaces/srv/StartMission \
  "{waypoints: [
      {x: 1.0, y: 0.0, yaw: 0.0, dwell_sec: 2.0, name: 'A'}
    ],
    loop: false,
    temporary: false}"
```

典型响应：

```text
success: true
message: Mission started
mission_id: ...
```

注意：`success=true` 只表示**任务已接受**，不表示已经到达终点。后续必须通过 `/waypoint_manager/status` 和 `/waypoint_manager/mission_feedback` 跟踪是否完成。

#### 4.2 观察状态变化

```bash
ros2 topic echo /waypoint_manager/status --once
ros2 topic echo /waypoint_manager/mission_feedback
```

常见状态包括：

- `IDLE`
- `NAVIGATING`
- `ARRIVED`
- `ALIGNING`
- `DWELLING`
- `PAUSED`
- `RETURNING_HOME`
- `COMPLETED`
- `FAILED`
- `CANCELLED`

#### 4.3 暂停 / 恢复 / 取消 / 返航 / 重置

```bash
ros2 service call /waypoint_manager/pause std_srvs/srv/Trigger "{}"
ros2 service call /waypoint_manager/resume std_srvs/srv/Trigger "{}"
ros2 service call /waypoint_manager/cancel std_srvs/srv/Trigger "{}"
ros2 service call /waypoint_manager/return_home std_srvs/srv/Trigger "{}"
ros2 service call /waypoint_manager/reset std_srvs/srv/Trigger "{}"
```

`temporary=true` 是特殊语义：根据 `mission_manager` 实现，它通常只能在当前任务处于 `PAUSED` 状态时启用，用来执行临时任务，结束后恢复之前暂停的主任务。业务系统初期建议只用：

```text
loop=false
temporary=false
```

#### 4.4 直接单点目标

`mission_manager` 也订阅：

```text
/move_base_simple/goal  (geometry_msgs/PoseStamped)
```

但该话题会立即触发单点导航，适合调试，不建议作为正式业务主接口。正式业务建议统一使用 `StartMission` 服务。

---

## 四、外部业务系统推荐对接方式

### 推荐方案：业务系统直接作为 ROS 2 节点接入

如果上层业务系统本身就是 ROS 2，推荐在机器人容器、同网段机器或机器人 host 上运行一个 ROS 2 节点：

- 调用 `/waypoint_manager/start_mission`；
- 订阅 `/waypoint_manager/status`；
- 订阅 `/waypoint_manager/mission_feedback`；
- 订阅 `/waypoint_manager/system_health`；
- 调用 `/waypoint_manager/pause/resume/cancel/return_home/reset`；
- 不直接发布 `/cmd_vel`；
- 不直接启动/控制 `/neupan/nav_path`；
- 不改变 `ROS_DOMAIN_ID=98`。

推荐由业务侧维护一个 Node，内部做状态机：

```text
WAIT_FOR_READY
    ↓
SUBMIT_MISSION
    ↓
WAIT_ACCEPTED
    ↓
TRACKING
    ├── COMPLETED
    ├── FAILED
    ├── CANCELLED
    └── TIMEOUT / 外部取消
```

#### 最小 rclpy 参考骨架

```python
#!/usr/bin/env python3
import rclpy
from rclpy.node import Node
from rclpy.qos import QoSProfile, DurabilityPolicy, ReliabilityPolicy

from nav_interfaces.srv import StartMission
from nav_interfaces.msg import Waypoint, MissionStatus, MissionEvent
from std_srvs.srv import Trigger


class ExternalNavClient(Node):
    def __init__(self):
        super().__init__("external_nav_client")
        latched = QoSProfile(
            depth=10,
            durability=DurabilityPolicy.TRANSIENT_LOCAL,
            reliability=ReliabilityPolicy.RELIABLE,
        )
        self.latest_status = None
        self.latest_event = None

        self.create_subscription(
            MissionStatus, "/waypoint_manager/status",
            self.on_status, latched)
        self.create_subscription(
            MissionEvent, "/waypoint_manager/mission_feedback",
            self.on_event, 20)

        self.start_client = self.create_client(
            StartMission, "/waypoint_manager/start_mission")
        self.cancel_client = self.create_client(
            Trigger, "/waypoint_manager/cancel")

    def on_status(self, msg):
        self.latest_status = msg
        self.get_logger().info(
            f"state={msg.state} mission={msg.mission_id} "
            f"idx={msg.current_waypoint_idx}/{msg.total_waypoints} "
            f"dist={msg.distance_to_target_m:.2f}")

    def on_event(self, msg):
        self.latest_event = msg
        self.get_logger().info(
            f"event={msg.event} idx={msg.waypoint_idx} msg={msg.message}")

    def send_mission(self, x, y, yaw=0.0, dwell_sec=0.0, name="A"):
        if not self.start_client.wait_for_service(timeout_sec=5.0):
            raise RuntimeError("/waypoint_manager/start_mission not available")

        req = StartMission.Request()
        req.loop = False
        req.temporary = False
        w = Waypoint()
        w.x = float(x)
        w.y = float(y)
        w.yaw = float(yaw)
        w.dwell_sec = float(dwell_sec)
        w.name = str(name)
        req.waypoints = [w]

        future = self.start_client.call_async(req)
        rclpy.spin_until_future_complete(self, future, timeout_sec=10.0)
        if not future.done() or future.result() is None:
            raise RuntimeError("start_mission timeout")
        res = future.result()
        if not res.success:
            raise RuntimeError(res.message)
        return res.mission_id
```

该骨架先只订阅和发任务；实际业务还需要增加：

- 重试/超时；
- `mission_id` 匹配；
- `COMPLETED/FAILED/CANCELLED` 终态处理；
- 外部取消时调用 `/waypoint_manager/cancel`；
- 状态中断/健康异常告警。

---

## 五、如果业务系统不是 ROS 2，怎么办？

不要让网页、Java、Go 或 MQTT 系统直接理解所有 ROS 2 服务；推荐在机器人侧放一个 **ROS 2 Bridge 节点**：

```text
外部业务系统
    │ HTTP / WebSocket / MQTT / TCP
    ▼
ons2_bridge_node (ROS 2)
    ├── service client: /waypoint_manager/start_mission
    ├── subscriber: /waypoint_manager/status
    ├── subscriber: /waypoint_manager/mission_feedback
    └── service clients: pause/resume/cancel/reset
```

这样 ROS 2 服务发现、QoS、坐标系、重试都集中在机器人侧；外部系统只处理业务 JSON：

```json
{
  "mission_id": "...",
  "state": "NAVIGATING",
  "waypoint_index": 0,
  "distance_to_target_m": 1.2
}
```

如果外部业务系统也是 ROS 2，但运行在另一个网络域，使用 ROS 2 `domain_bridge` 或上述 Bridge 节点做跨域/跨网络隔离，不要依赖跨公网 DDS 多播。

---

## 六、接口速查表

| 接口 | 类型 | 用途 | 业务系统是否优先使用 |
|---|---|---|---|
| `/waypoint_manager/start_mission` | `nav_interfaces/srv/StartMission` | 下发一个或多个航点任务 | **是，主入口** |
| `/waypoint_manager/status` | `nav_interfaces/msg/MissionStatus` | 当前状态、航点、距离、进度 | **是，主反馈** |
| `/waypoint_manager/mission_feedback` | `nav_interfaces/msg/MissionEvent` | 任务事件流 | **是，主反馈** |
| `/waypoint_manager/pause` | `std_srvs/srv/Trigger` | 暂停任务 | 是 |
| `/waypoint_manager/resume` | `std_srvs/srv/Trigger` | 恢复任务 | 是 |
| `/waypoint_manager/cancel` | `std_srvs/srv/Trigger` | 取消任务 | 是 |
| `/waypoint_manager/return_home` | `std_srvs/srv/Trigger` | 返回返航点 | 是 |
| `/waypoint_manager/reset` | `std_srvs/srv/Trigger` | 清空并重置状态 | 是 |
| `/waypoint_manager/system_health` | `std_msgs/msg/String` JSON | 节点/安全门健康状态 | 是，业务健康检查 |
| `/map_planner/plan` | `nav_interfaces/srv/PlanPath` | 预规划路径 | 可选，路径预检查 |
| `/map_planner/validate_path` | `nav_interfaces/srv/ValidatePath` | 校验路径安全性 | 可选 |
| `/map_planner/plan_sequence` | `nav_interfaces/srv/PlanSequence` | 多目标路径规划 | 可选 |
| `/atomic_move/move` | `atomic_move/srv/Move` | 开环/闭环短距离移动 | 调试/校准用，业务避免直接调用 |
| `/atomic_move/turn` | `atomic_move/srv/Turn` | 原地转向 | 调试/校准用 |
| `/atomic_move/align` | `atomic_move/srv/AlignTo` | 位置/朝向对齐 | 调试/校准用 |
| `/neupan/nav_path` | `nav_interfaces/action/NavPath` | 局部规划器路径跟踪 Action | 内部接口，业务不直接调用 |
| `/neupan/replan` | `std_msgs/msg/Empty` | 触发局部重规划 | 内部接口 |
| `/neupan/stop` | `std_msgs/msg/Empty` | 停止局部规划 | 内部安全链路，业务不直接发 |
| `/move_base_simple/goal` | `geometry_msgs/msg/PoseStamped` | 单点立即导航 | 谨慎使用 |
| `/cmd_vel` | `geometry_msgs/msg/Twist` | 底盘速度输出 | **业务禁止与任务并行发布** |
| `/odin1/*` | 驱动话题/服务 | 传感器数据、保存地图、设备日志 | 传感器/维护使用 |

---

## 七、必须注意的坐标系与安全事项

1. **航点坐标系**
   - `StartMission` 的 `x/y/yaw` 默认在 `map` 坐标系；
   - `yaw` 单位是**弧度**，不是角度；
   - `+x` 向前，`+yaw` 逆时针；
   - 不要把 `odom` 坐标直接当 `map` 坐标发送。

2. **地图与重定位**
   - `--map` 对应栅格地图 `ros2_ws/src/map_planner/maps/<map>.yaml/.pgm`；
   - 重定位地图在 `customer_file/<map>.bin`；
   - 启动脚本的 Gate 1/Gate 2 不完成时，不要发送任务。

3. **不要抢 `/cmd_vel`**
   - 导航任务运行期间，外部系统不要发布 `/cmd_vel`；
   - 人工遥控/急停应走已有安全链路或停掉导航任务。

4. **`StartMission` 的 `temporary`**
   - 正常业务流程使用 `temporary=false`；
   - `temporary=true` 依赖当前 `PAUSED` 状态，属于临时任务语义，初次接入不要使用。

5. **服务调用超时要处理**
   - 服务返回失败不等于机器人没动；
   - 先检查 `/waypoint_manager/status`，必要时调用 `/waypoint_manager/cancel` 或 `/waypoint_manager/reset`。

---

## 八、建议的验收顺序

按这个顺序完成后，即可具备与外部业务系统对接的能力：

1. 在 mock 模式下能列出全部节点/话题/服务/动作；
2. 能订阅 `/waypoint_manager/status` 并看到 `IDLE`；
3. 能通过 CLI 发送一个航点并收到 `COMPLETED`；
4. 能在任务中途调用 `pause/resume/cancel/reset`；
5. 能读取 `/waypoint_manager/system_health` 并识别 `all_ok=false`；
6. 写出只读 rclpy 节点；
7. 写出 `StartMission` 客户端并追踪 `mission_id`；
8. 用 mock Odin + 空地图完成端到端业务联调；
9. 再在真实 Odin/真实地图上做低速、短距离、有急停保护的验证；
10. 最后才接入正式上层业务系统，并增加日志、超时、重试和告警。
