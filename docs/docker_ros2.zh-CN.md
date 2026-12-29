# Docker 部署与启动（ROS 2 Jazzy / Ubuntu 24.04）

**中文** | [English](docker_ros2.md)

在**不升级宿主机系统**的前提下，用容器跑完整的 ONS2 ROS 2 栈（Jazzy + NeuPAN）。
适用于宿主机为 Ubuntu 22.04（或其它非 24.04 发行版）、不想在本机装 ROS 2 Jazzy 的场景。
宿主机为 Ubuntu 24.04 且已装 ROS 2 Jazzy 时，可直接按 [01 · 快速开始](usage/01_quick_start.zh-CN.md) 本机运行，无需 Docker。

> x86_64 使用 `docker/Dockerfile.jazzy` + `docker/docker-compose.ros2.yml`（ROS 2 Jazzy 环境 + SW01 SDK 的 `x86_64` 库）。
> **Jetson Orin（Ubuntu 22.04 / arm64）**使用 `docker/Dockerfile.jazzy.arm64` + `docker/docker-compose.ros2.arm64.yml`（见 [§8](#8-jetson-orinarm64)）。
> Jetson（ROS 1 Noetic）请继续使用 [docker/docker-compose.yml](../docker/docker-compose.yml)。

## 0. 文件与运行方式

当前镜像是**纯环境镜像**：只包含编译/运行时依赖，不包含项目源码和 `ros2_ws/install` 编译产物。
源码、编译产物、地图和配置都在启动容器时通过 compose 从宿主机挂载。

| 文件 | 作用 |
|---|---|
| `docker/Dockerfile.jazzy` | 构建 x86 环境镜像 `odin-nav:jazzy` |
| `docker/docker-compose.ros2.yml` | 运行 x86 容器（挂载源码、`ros2_ws/install`、地图、配置和日志） |
| `docker/Dockerfile.jazzy.arm64` | 构建 arm64 环境镜像 `odin-nav:jazzy-arm64`（Jetson Orin） |
| `docker/docker-compose.ros2.arm64.yml` | 运行 arm64 容器 |
| `docker/entrypoint.ros2.sh` | 容器入口：加载 ROS 2 与挂载的 `install/setup.bash` |
| `scripts/build_x86.sh` | 自动检测/构建 x86 环境镜像，并本地编译 `ros2_ws` 到 `ros2_ws/install` |
| `scripts/build_arm64.sh` | 本地 x86 交叉编译 arm64 `ros2_ws` 到 `ros2_ws/install_arm64`；本地镜像缺失时自动构建 arm64 环境镜像 |
| `scripts/build_image.sh` | 单独构建环境镜像：`x86` / `arm64` / `all`，可传 `--no-cache`、`--tag`、`--base-image`、torch 源等 |
| `scripts/deploy_arm64.sh` | 将 arm64 编译产物及运行文件通过 SSH/rsync 同步到机器人 |
| `scripts/start.sh` | 统一 Docker 启动入口：x86 本地 / arm64 机器人本地 / arm64 SSH 远程启动 |

容器内路径（通过 compose 挂载自宿主机仓库）：

| 容器内路径 | 宿主机来源 | 说明 |
|---|---|---|
| `/opt/odin` | 入口工作目录 | 仓库根目录 |
| `/opt/odin/ros2_ws/install` | `ros2_ws/install` | 编译产物；arm64 机器人上由 `deploy_arm64.sh` 从 `install_arm64` 同步 |
| `/opt/odin/ros2_ws/src` | `ros2_ws/src` | 含 `map_planner/maps`、launch、`control_command.yaml` 等配置 |
| `/opt/odin/ros2_ws/scripts` | `ros2_ws/scripts` | 运行辅助脚本 |
| `/opt/odin/NeuPAN`、`scripts`、`robots`、`web_console`、`sru`、`perception` | 仓库同名目录 | 源码、配置、启动脚本 |
| `/opt/odin/customer_file` | `customer_file` | Odin 重定位地图 `.bin` |
| `/root/go2_logs` | `docker/logs/ros2` | `ons2_*.sh` 运行日志 |
| `/opt/odin/maps/pcd` | `docker/maps/pcd` | 点云等中间文件 |

> 容器名统一为 `odin-nav`（compose 中 `container_name: odin-nav`）。
> 使用 `docker compose run` 时它是一次性容器，不会采用 `container_name`，所以启动命令要加 `--name odin-nav`。

## 1. 前置条件

- 宿主机已安装 Docker 与 Docker Compose v2（`docker compose version` 可用）。
- 宿主机 USB 权限：容器使用 `privileged: true` + `/dev/bus/usb` 直通；宿主访问 Odin1 的 udev 规则见 [README §4.1.2](../README.zh-CN.md#412-odin1-usb-规则)。
- 已在仓库根目录初始化驱动子模块（**编译 `ros2_ws` 前完成**）：
  ```bash
  git submodule update --init ros2_ws/src/odin_ros_driver
  ```
- 准备地图文件（源码仓库通常不包含，需自行放入）：
  - 栅格地图：`ros2_ws/src/map_planner/maps/<name>.yaml`、`<name>.pgm`（保留 `empty.yaml` / `empty.pgm`）
  - 重定位地图：`customer_file/<name>.bin`
- 仅在 **arm64 交叉编译/部署** 时需要：
  - 本地 qemu binfmt：存在 `/proc/sys/fs/binfmt_misc/qemu-aarch64`；没有时执行：
    ```bash
    docker run --privileged --rm docker.m.daocloud.io/tonistiigi/binfmt --install arm64
    ```
  - 机器人可 SSH 连接（默认用户 `ssr`、默认密码 `123456`，脚本认证失败时会提示重新输入）；机器人上需要有 Docker、`rsync` 和项目目录 `/home/ssr/odin-test/Odin-Nav-Stack2`。

> 修改源码不再需要重建镜像；只有 Dockerfile 或系统/Python 依赖变化时才重建环境镜像。

## 2. 环境镜像与项目编译

### 2.1 x86 环境镜像与编译

推荐直接使用脚本，它会自动完成镜像检测、权限修复和增量编译：

```bash
bash scripts/build_x86.sh
```

脚本行为：

1. 检查本地 `odin-nav:jazzy` 是否存在、架构是否为 `amd64`、是否带有 `org.ons2.env_only=true` 标签；
2. 不满足时自动用 `docker/Dockerfile.jazzy` 构建环境镜像；
3. 自动修复历史构建目录中 root 属主文件；
4. 启动编译容器，挂载 `NeuPAN`、`sru`、`ros2_ws/src`、`build`、`install`、`log`，执行增量 `colcon build`。

编译产物：`ros2_ws/install/`。

手动构建镜像（可选，国内网络参数）：

```bash
docker build -f docker/Dockerfile.jazzy \
  --build-arg BASE_IMAGE=docker.m.daocloud.io/library/ros:jazzy-ros-base \
  --build-arg USE_CN_MIRROR=true \
  -t odin-nav:jazzy .
```

验证镜像：

```bash
docker image inspect --format '{{.Architecture}} {{ index .Config.Labels "org.ons2.env_only" }}' odin-nav:jazzy
# 预期: amd64 true

docker run --rm \
  -v "$PWD/NeuPAN:/opt/odin/NeuPAN:ro" \
  odin-nav:jazzy bash -lc '
  python3 -c "import numpy, scipy, cvxpy, cvxpylayers, sklearn, torch, neupan; \
    print(\"numpy\", numpy.__version__, \"torch\", torch.__version__)"
'
```

`numpy` 应为 **1.26.4**（必须 `< 2`，见 [§7 常见问题](#7-常见问题)）。环境镜像不含 `ros2_ws` 编译产物，`ros2 pkg list` 需在挂载 `ros2_ws/install` 后查看。

### 2.2 arm64 环境镜像与交叉编译

在本地 x86 上执行：

```bash
bash scripts/build_arm64.sh
```

脚本行为：

1. 检查 qemu-aarch64 binfmt；
2. 检查本地 `odin-nav:jazzy-arm64` 是否存在、架构是否为 `arm64`、是否带 `org.ons2.env_only=true` 标签；不满足时自动用 `docker/Dockerfile.jazzy.arm64` 构建环境镜像；
3. 自动修复历史构建目录中 root 属主文件；
4. 用 `docker run --platform linux/arm64` 启动编译容器，挂载 `NeuPAN`、`sru`、`ros2_ws/src`、`build_arm64`、`install_arm64`、`log_arm64`，执行增量 `colcon build`。

编译产物：`ros2_ws/install_arm64/`。

> qemu 模拟 arm64 首次启动/构建较慢，之后可复用 `build_arm64`/`install_arm64` 增量缓存。
> 编译时已绕过镜像 entrypoint，避免重复加载已有工作空间；终端会显示 colcon 动态进度行。

### 2.3 依赖版本锁定（不要随意放开）

| 包 | 版本 | 原因 |
|---|---|---|
| numpy | 1.26.4 | 与 ROS 2 Jazzy 系统 `cv_bridge` 的 ABI 兼容 |
| scipy | 1.13.0 | 与 numpy 1.26 兼容，NeuPAN 要求 `scipy<=1.13.0` |
| cvxpy | 1.7.5 | 1.8+ 强制要求 `numpy>=2`，会拖垮依赖解析（Py3.12 下回退到源码编译并失败） |
| cvxpylayers | 1.0.4 | 要求 `cvxpy>=1.7.4`，同时兼容 numpy 1.x |
| torch | 2.16.0+cpu | CPU 版本，避免大体积 CUDA 依赖 |
| setuptools | 79.x（`<80`） | `colcon-core` 要求 `setuptools<80` |

这些约束写在 `docker/Dockerfile.jazzy` 的 `/tmp/constraints.txt` 中。

## 3. 地图与配置文件

`scripts/ons2_*.sh` 读取的是仓库内固定路径，容器通过挂载映射到宿主机：

| 内容 | 宿主机路径（相对仓库根） | 容器内路径 | 说明 |
|---|---|---|---|
| 栅格地图 `<name>.yaml` + `<name>.pgm` | `ros2_ws/src/map_planner/maps/` | 同左 | `--map=<name>` 使用；**须保留仓库自带的 `empty.yaml` / `empty.pgm`**（无图导航用） |
| Odin 重定位地图 `<name>.bin` | `customer_file/` | `/opt/odin/customer_file/` | 与栅格地图同名 |
| 运行日志 | `docker/logs/ros2/` | `/root/go2_logs/` | `ons2_*.sh` 各窗口的 `tee` 日志 |
| 点云等处理中间文件 | `docker/maps/pcd/` | `/opt/odin/maps/pcd/` | 可选 |

本地直接运行 x86 compose 时，建议先创建目录：

```bash
mkdir -p customer_file docker/logs/ros2 docker/maps/pcd
```

放入地图后，用 `--map=<name>` 选择。例如：

```text
ros2_ws/src/map_planner/maps/site_a.yaml
ros2_ws/src/map_planner/maps/site_a.pgm
customer_file/site_a.bin
```

> 每次启动 `ons2_*.sh` 时，脚本会自动改写
> `/opt/odin/ros2_ws/src/odin_ros_driver/config/control_command.yaml`
> 中的 `relocalization_map_abs_path`。该文件现在是宿主机 `ros2_ws/src` 的挂载文件，修改会写回宿主机源码；提交前如不需要这些运行时改动，请检查该文件。
>
> 部署到机器人时，`deploy_arm64.sh` 会自动同步 `ros2_ws/src`（含地图/配置）和 `customer_file`；本地需先准备好地图文件。

## 4. 启动容器

> **重要：导航栈运行在容器内的 tmux 会话里，容器退出则全部进程终止。**
> 所以请先进入一个交互式容器 shell，再在容器内启动 / 停止导航栈；
> 不要用 `docker run ... bash scripts/ons2_sw01.sh` 这种一次性命令。

### 4.1 方式 A：start.sh / compose（推荐）

统一使用启动脚本（内部封装了 compose 命令和 arm64 SSH 启动）：

```bash
# x86 本地启动
bash scripts/start.sh x86

# arm64 机器人本机启动（不加 IP 默认本地）
bash scripts/start.sh arm64

# 从开发机 SSH 到 arm64 机器人启动（默认密码 123456）
bash scripts/start.sh arm64 192.168.10.150
```

等价的 compose 命令：

```bash
# x86
docker compose -f docker/docker-compose.ros2.yml run --rm --name odin-nav odin-nav

# arm64 本机
docker compose -f docker/docker-compose.ros2.arm64.yml run --rm --name odin-nav odin-nav
```

> `docker compose run` 不会使用 compose 的 `container_name`，因此脚本内部和上面的 compose 命令都显式加了 `--name odin-nav`；退出后容器自动删除。

容器内就是一个已配置好的 bash，提示符下即可运行启动脚本：

```bash
# 容器内 /opt/odin
bash scripts/ons2_sw01.sh --map=site_a
```

- 就绪闸门输出在当前终端；长驻节点跑在 tmux 会话 `ons2_sw01` 里。
- 查看各窗口（`odin / map_server / sw01 / mission / atomic / waypoint / rosbridge / foxglove / health / control`）：
  ```bash
  tmux attach -t ons2_sw01          # 离开会话用 Ctrl-b 然后 d
  ```
- 停止：
  ```bash
  bash scripts/ons2_sw01_stop.sh
  ```
- 停止后 `exit` 退出容器（`--rm` 会自动删除容器）。

### 4.2 方式 B：docker run

不使用 compose 时，等价的挂载与参数如下：

```bash
docker run -it --rm \
  --name odin-nav \
  --network host \
  --privileged \
  -v /dev/bus/usb:/dev/bus/usb \
  -e ROS_DOMAIN_ID=0 \
  -e RMW_IMPLEMENTATION=rmw_cyclonedds_cpp \
  -v "$PWD/NeuPAN:/opt/odin/NeuPAN" \
  -v "$PWD/ros2_ws/src:/opt/odin/ros2_ws/src" \
  -v "$PWD/ros2_ws/install:/opt/odin/ros2_ws/install:ro" \
  -v "$PWD/ros2_ws/scripts:/opt/odin/ros2_ws/scripts:ro" \
  -v "$PWD/scripts:/opt/odin/scripts" \
  -v "$PWD/robots:/opt/odin/robots" \
  -v "$PWD/web_console:/opt/odin/web_console" \
  -v "$PWD/sru:/opt/odin/sru" \
  -v "$PWD/perception:/opt/odin/perception" \
  -v "$PWD/customer_file:/opt/odin/customer_file" \
  -v "$PWD/docker/logs/ros2:/root/go2_logs" \
  -v "$PWD/docker/maps/pcd:/opt/odin/maps/pcd" \
  odin-nav:jazzy
```

进入容器后同样执行 `bash scripts/ons2_sw01.sh --map=site_a`。

### 4.3 无图导航（mapless）

```bash
# 容器内
bash scripts/ons2_sw01_mapless.sh
```

它会使用 `ros2_ws/src/map_planner/maps/empty.yaml/.pgm` 作为空白地图，并且不接受 `--map`。
因此挂载 `ros2_ws/src/map_planner/maps` 时**不要覆盖掉 `empty.yaml` / `empty.pgm`**
（直接按 §3 挂载宿主机仓库目录即可，仓库里已自带）。

无硬件冒烟：

```bash
bash scripts/ons2_sw01_mapless.sh --mock-odin --skip-reloc
```

### 4.4 建图（mapping）

`scripts/ons2_sw01_mapping.sh` 用于在线建图，**不会启动导航栈**
（不启动 `mission_manager` / `atomic_move` / `waypoint` / `control`，也不下发速度指令）。
它只做三件事：

1. 以 SLAM 模式（`custom_map_mode: 1`）启动 Odin 驱动；
2. 按需录制 MindCloud / XAI 原始数据（`recorddata: 1`，输出 `.olx`）；
3. 启动 `pointcloud_saver` 累积 `/odin1/cloud_slam` 点云为 PCD，并自动拉起 rosbridge / Foxglove 可视化。

```bash
# 容器内 /opt/odin
bash scripts/ons2_sw01_mapping.sh --map=site_a
```

- `--map=NAME`：输出地图名，默认 `mymap`。
  - `.bin` → `customer_file/<name>.bin`（容器内 `/opt/odin/customer_file/`，已挂载到宿主机 `customer_file/`）
  - `.pcd` → `maps/pcd/<name>.pcd`（容器内 `/opt/odin/maps/pcd/`，已挂载到宿主机 `docker/maps/pcd/`）
- `--no-recorddata`：不录制 `.olx` 原始数据（`recorddata: 0`）。
- `-h` / `--help`：查看用法。

脚本会改写容器内 `/opt/odin/ros2_ws/src/odin_ros_driver/config/control_command.yaml`：
`custom_map_mode: 1`、`recorddata: <0|1>`、`use_host_ros_time: 1`，以及
`mapping_result_dest_dir` / `mapping_result_file_name`（指向 `customer_file/<name>.bin`）。
现在 `ros2_ws/src` 是宿主机挂载目录，配置修改会写回宿主机源文件；如不想提交运行时改动，请在提交前检查 `control_command.yaml`。

建图过程中可用 Foxglove（`ws://<宿主机IP>:8765`）或 rosbridge（`ws://<宿主机IP>:9090`）观察点云与轨迹。

建图完成后，在**另一个容器内 shell**（需自行 `source`，见 §4.8）执行保存命令：

```bash
source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash
export ROS_DOMAIN_ID=0
export RMW_IMPLEMENTATION=rmw_cyclonedds_cpp

# 1) 停止点云累积并保存 3D PCD（写入 /opt/odin/maps/pcd/site_a.pcd）
ros2 service call /pointcloud_saver/stop_recording std_srvs/srv/Trigger '{}'
ros2 service call /pointcloud_saver/save_map pointcloud_saver/srv/SaveMap \
  "{filename: 'site_a.pcd', voxel_size: 0.05, apply_statistical_filter: true}"

# 2) 保存 Odin 重定位地图 .bin（写入 /opt/odin/customer_file/site_a.bin）
ros2 service call /odin1/save_map odin_ros_driver/srv/SaveMap '{value: 1}'

# 3) 将 PCD 转为 2D 导航栅格地图（.yaml + .pgm）
python3 /opt/odin/scripts/map_processing/pcd_to_pgm.py \
  /opt/odin/maps/pcd/site_a.pcd \
  -o /opt/odin/ros2_ws/src/map_planner/maps/site_a \
  --lidar-height <传感器高度>

# 4) 停止建图进程
bash /opt/odin/scripts/ons2_sw01_stop.sh

# 5) 用新地图启动导航
bash /opt/odin/scripts/ons2_sw01.sh --map=site_a
```

> 建图脚本与 `ons2_sw01.sh` 共用 tmux 会话名 `ons2_sw01`，停止仍使用 `bash scripts/ons2_sw01_stop.sh`。
> 启动导航脚本时会把 `recorddata` 重置为 `0`，避免导航期间继续录制原始数据。
> `pcd_to_pgm.py` 的 `--lidar-height` 为雷达/传感器离地高度，具体取值请参考
> [map-tutorial](map-tutorial/map-tutorial.zh-CN.md)。

### 4.5 无硬件冒烟测试

没有连接 Odin1 / 底盘时，可用 mock Odin 节点验证节点是否能拉起（已实测可拉起全栈）：

```bash
# 容器内
bash scripts/ons2_sw01.sh --map=empty --mock-odin --skip-reloc
```

- `--mock-odin`：用 `ros2_ws/scripts/mock_odin_driver.py` 替代 Odin 驱动。
- `--skip-reloc`：跳过重定位闸门（仅限台架/无硬件测试，**不要用于真机导航**）。
- `--map=empty`：使用仓库自带的空白地图 `empty.yaml`；不指定 `--map` 时脚本会用默认名
  `map_opt`，并打印 `map file not found: .../map_opt.yaml` 警告（不影响启动）。
- 未接底盘时 `sw01_ros_control` 可能持续打印重连日志，属正常现象。

### 4.6 发送任务与交互控制

进入容器内 tmux 的 `control` 窗口（`ons2_sw01.sh` 已启动 `test_nav_control_ros2.py --allow-motion`）：

```bash
tmux attach -t ons2_sw01 \; select-window -t control
```

或者另开一个容器内 shell 执行（注意新 shell 需要自行 source）：

```bash
docker exec -it odin-nav bash -lc '
  source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash
  export ROS_DOMAIN_ID=0
  export RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
  python3 /opt/odin/ros2_ws/scripts/test_nav_control_ros2.py --allow-motion
'
```

任务下发方式、`/waypoint_manager` 服务的用法见
[01 · 快速开始 §4](usage/01_quick_start.zh-CN.md#4-发送任务与交互控制台)。

### 4.7 Web 控制端与 Foxglove

容器使用 `network_mode: host`，因此容器内监听的端口直接暴露在宿主机上：

- **Web 控制端（`:18090`）**：在容器内另开一个 tmux 窗口或执行 `docker compose run` 的另一个 shell：
  ```bash
  # 容器内
  python3 -m web_console.run --port 18090 --profile sw01
  ```
  然后浏览器打开 `http://<宿主机IP>:18090`；`--profile` 可按实际机器人改成 `my_robot` 或留空自动识别。详见 [Web 控制端指南](web_console.zh-CN.md)。
- **Foxglove（`:8765`）** / **rosbridge（`:9090`）**：由 `ons2_sw01.sh` 自动拉起，
  连接 `ws://<宿主机IP>:8765`（Foxglove WebSocket）或 `ws://<宿主机IP>:9090`（rosbridge）。

### 4.8 关于 `docker exec` 里的环境

`entrypoint.ros2.sh` 的 `source` 只作用于容器主进程及其子进程。
通过 `docker exec` 新开的 shell **不会**自动加载 ROS 2 环境，需要先执行：

```bash
source /opt/ros/jazzy/setup.bash
source /opt/odin/ros2_ws/install/setup.bash
export ROS_DOMAIN_ID=0
export RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
```

## 5. 从源码到机器人运行（arm64 部署流程）

`scripts/deploy_arm64.sh` 只负责**同步**，不再重新编译。推荐把“编译”和“部署”分开：

### 5.1 首次初始化：机器人没有源码、没有镜像

1. 本地准备子模块、地图、SSH 连通和 qemu binfmt（见 [§1](#1-前置条件)）。

2. 首次把完整项目源码和 `docker/` 配置同步到机器人（后续部署脚本也会同步 `scripts/`、`ros2_ws/scripts/` 和 `docker/` 配置，但首次仍建议完整同步一次项目）：

   ```bash
   ssh ssr@192.168.10.150 'mkdir -p /home/ssr/odin-test/Odin-Nav-Stack2'

   rsync -az \
     --exclude '.git/' \
     --exclude 'ros2_ws/build/' \
     --exclude 'ros2_ws/install/' \
     --exclude 'ros2_ws/log/' \
     --exclude 'ros2_ws/build_arm64/' \
     --exclude 'ros2_ws/install_arm64/' \
     --exclude 'ros2_ws/log_arm64/' \
     ./ \
     ssr@192.168.10.150:/home/ssr/odin-test/Odin-Nav-Stack2/
   ```

3. 本地交叉编译 arm64 产物：

   ```bash
   bash scripts/build_arm64.sh
   ```

   产物写入 `ros2_ws/install_arm64/`。

4. 将 arm64 环境镜像传到机器人（只需一次，或依赖变化后重建时再传）：

   ```bash
   docker save odin-nav:jazzy-arm64 | gzip -1 | \
     ssh ssr@192.168.10.150 'gunzip | docker load'
   ```

   也可以在机器人上原生构建环境镜像：

   ```bash
   ssh ssr@192.168.10.150
   cd /home/ssr/odin-test/Odin-Nav-Stack2
   docker compose -f docker/docker-compose.ros2.arm64.yml build
   ```

   注意本地的 x86 镜像 `odin-nav:jazzy` 不能给 Orin 使用；机器人需要 `odin-nav:jazzy-arm64`。

5. 同步编译产物、地图、配置和运行脚本：

   ```bash
   bash scripts/deploy_arm64.sh 192.168.10.150
   ```

   `deploy_arm64.sh` 说明：

   - 默认 SSH 密码为 `123456`；认证失败时会提示重新输入密码。也可用第二个参数或环境变量覆盖：
     ```bash
     bash scripts/deploy_arm64.sh 192.168.10.150 <密码>
     ROBOT_PASSWORD=<密码> bash scripts/deploy_arm64.sh 192.168.10.150
     ```
   - 默认用户 `ssr`，远端项目目录固定为 `/home/ssr/odin-test/Odin-Nav-Stack2`（可用 `REMOTE_USER` / `REMOTE_ROOT` 覆盖）。
   - 自动创建远端运行目录：`customer_file`、`docker/logs/ros2`、`docker/maps/pcd`、`ros2_ws/install`、`ros2_ws/src` 等。
   - `ros2_ws/install_arm64/` 通过 `--delete` 覆盖远端 `ros2_ws/install/`，旧 x86 产物会被替换为 arm64 产物。
   - 同步 `ros2_ws/src`（含地图、launch、`control_command.yaml`）、`customer_file`、`scripts`、`ros2_ws/scripts`、`docker/` 配置、`robots`、`NeuPAN`、`web_console`、`sru`、`perception`；非 `install` 目录不删除远端独有文件，同名文件会被本地覆盖。`docker/logs/` 和 `docker/maps/` 会被排除，保留机器人日志和点云。
   - 不会同步环境镜像。

6. 启动机器人容器：

   在本地开发机直接通过脚本 SSH 启动（默认密码 `123456`）：

   ```bash
   bash scripts/start.sh arm64 192.168.10.150
   ```

   也可以登录机器人后本机启动：

   ```bash
   ssh ssr@192.168.10.150
   cd /home/ssr/odin-test/Odin-Nav-Stack2
   bash scripts/start.sh arm64
   ```

   等价 compose 命令：

   ```bash
   docker compose -f docker/docker-compose.ros2.arm64.yml \
     run --rm --name odin-nav odin-nav
   ```

   进入容器后按 profile 启动：

   ```bash
   # my_robot profile
   bash scripts/ons2_my_robot.sh --map=<地图名>

   # sw01 profile
   bash scripts/ons2_sw01.sh --map=<地图名>
   ```

   查看控制台：

   ```bash
   tmux attach -t ons2_my_robot \; select-window -t control
   ```

### 5.2 日常更新（多台机器人）

```bash
# 1. 本地改代码后只编译一次
bash scripts/build_arm64.sh

# 2. 分别同步到多台机器人，不会重复编译
bash scripts/deploy_arm64.sh 192.168.10.150
bash scripts/deploy_arm64.sh 192.168.10.151

# 3. 启动目标机器人容器（默认密码 123456）
bash scripts/start.sh arm64 192.168.10.150
```

- 只改地图/配置、不改需要编译的代码：可跳过 `build_arm64.sh`，直接执行 `deploy_arm64.sh`。
- 修改了 `docker/` 配置：需要单独同步一次，例如：
  ```bash
  rsync -az docker/ ssr@192.168.10.150:/home/ssr/odin-test/Odin-Nav-Stack2/docker/
  ```
- 修改了 `Dockerfile` 或依赖：本地重建 `odin-nav:jazzy-arm64`，再传一次镜像到机器人。

## 6. 日常维护与重建

```bash
# 查看镜像/容器
docker images | grep odin-nav
docker ps -a

# x86 增量编译
bash scripts/build_x86.sh

# arm64 增量交叉编译
bash scripts/build_arm64.sh

# 强制全量重编（需要时）
rm -rf ros2_ws/build ros2_ws/install ros2_ws/log
bash scripts/build_x86.sh

rm -rf ros2_ws/build_arm64 ros2_ws/install_arm64 ros2_ws/log_arm64
bash scripts/build_arm64.sh
```

- 只改**地图/配置**：不需要重编、不需要重建镜像，重启 `ons2_*.sh` 即可。
- 改 **ROS 2 源码/脚本/机器人配置**：运行对应编译脚本，再重启容器；不需要重建环境镜像。
- 只有改了 `Dockerfile`、系统包或 Python 依赖时才需要重建环境镜像：
  - 可删除旧镜像后运行编译脚本，脚本会自动重建：
    ```bash
    docker rmi odin-nav:jazzy
    bash scripts/build_x86.sh
    ```
  - arm64：
    ```bash
    docker rmi odin-nav:jazzy-arm64
    bash scripts/build_arm64.sh
    # 重建后需要重新传到机器人
    docker save odin-nav:jazzy-arm64 | gzip -1 | ssh ssr@192.168.10.150 'gunzip | docker load'
    ```
- 两个编译脚本都复用各自目录的增量缓存，不清空重建；并会在发现历史 root 属主文件时自动 `chown` 修复。arm64 首次在 qemu 下构建较慢，之后复用缓存。

## 7. 常见问题

| 现象 | 原因 / 解决 |
|---|---|
| 构建环境镜像时 pip 回溯并编译 `scikit-learn` 失败 | 缺 `numpy<2` / `cvxpy<1.8` 约束；保留 Dockerfile 中的 `/tmp/constraints.txt`（`numpy<2, scipy==1.13.0, cvxpy==1.7.5, cvxpylayers==1.0.4, setuptools<80`） |
| 构建时 `download.pytorch.org` / `packages.ros.org` 超时 | 使用 `USE_CN_MIRROR=true`（基础镜像走 daocloud，apt/pip 走清华源，torch CPU 走 SJTU 源） |
| `ModuleNotFoundError: No module named 'tkinter'` | 环境镜像已安装 `python3-tk`；修改基础镜像时需保留 |
| 环境镜像里 `ros2 pkg list` 看不到项目包 | 环境镜像不再包含 `ros2_ws/install`；需要通过 compose 挂载编译产物，或先运行 `build_x86.sh` / `build_arm64.sh` |
| x86 编译出现 `PermissionError` 或 `Could not find a primary shell extension` | 旧 `ros2_ws/build` / `install` 中有 root 属主文件；`build_x86.sh` / `build_arm64.sh` 会自动检测并 `chown` 修复 |
| arm64 执行 `build_arm64.sh` 很早地停在 `[build] 本地交叉编译...` | qemu 模拟 arm64 启动 Bash/colcon 本身很慢；脚本已绕过 entrypoint 重复加载 `install`，首次启动/包发现可能需要几十秒，确认 qemu CPU 在运行即可 |
| arm64 编译缺少 `./sru` | 交叉编译已挂载 `sru:/opt/odin/sru:ro`；`ros2_ws/src/sru_nav/sru` 是指向 `sru/src` 的符号链接，不要只挂载 `ros2_ws/src` |
| `docker compose run` 容器名是随机后缀 | `run` 是一次性容器，忽略 `container_name`；使用 `--name odin-nav`，或清理旧的 `docker-odin-nav-run-*` 容器 |
| 退出容器后导航栈消失 | 栈运行在容器内 tmux 中，容器退出即终止；先 `bash scripts/ons2_*_stop.sh` 再 `exit` |
| `docker exec` 进容器后 `ros2: command not found` | 新 shell 不会自动 source；执行 `source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash` |
| 容器内找不到 `empty.yaml` / `empty.pgm` 或地图 | 确认宿主机 `ros2_ws/src/map_planner/maps` 存在且已通过 `ros2_ws/src` 挂载；保留仓库自带 `empty.*` |
| `[FAIL] odin driver process not found` | 查看 `tmux capture-pane -p -t ons2_<profile>:odin \| tail`；确认 `rviz2` 已安装、`lsusb` 能看到 Odin1（`2207:0019`）或用 `--mock-odin` |
| `[ERROR] [rviz2-5]: process has died ... exit code -6` | 容器无 X 显示，rviz2 自行退出，不影响导航；可忽略 |
| `WARN: map file not found: .../map_opt.yaml` | 不传 `--map` 默认 `map_opt`；无图用 `--map=empty` 或 `ons2_*_mapless.sh`，真实导航传 `--map=<name>` |
| 更换 `--map` 后重定位路径不对 | 每次启动脚本会重写挂载的 `ros2_ws/src/odin_ros_driver/config/control_command.yaml`；重启脚本即可；注意修改会写回宿主机源文件 |
| 容器内访问不到 Odin1 | 确认 compose 中 `privileged: true` 保留；宿主机 `lsusb` 能看到 `2207:0019`。当前 compose 使用目录挂载 `/dev/bus/usb:/dev/bus/usb`，支持容器运行中重新插拔；旧容器需重启加载新配置 |
| 开机后 Odin 未识别，重新插拔容器内仍看不到 | 容器可能早于 USB 设备枚举启动；旧版 `devices:` 只在容器创建时生成设备节点，重新插拔不会同步进容器。请使用当前目录挂载配置并重启容器；启动前可用宿主机 `lsusb | grep 2207` 确认设备已枚举 |
| 想用 GPU | 需 NVIDIA Container Toolkit；取消 compose 中 `runtime: nvidia` 注释并使用 GPU 版 torch 重建环境镜像（arm64 见 §8） |
| 宿主机重启后栈 | 容器不会自启（compose `run --rm` 是一次性的）；需要常驻可自行使用 `docker compose up -d`/systemd，或原生部署 |
| 缺少挂载目录导致权限问题 | 机器人端 `deploy_arm64.sh` 会自动创建 `customer_file`、`docker/logs/ros2`、`docker/maps/pcd`；本地 x86 compose 可预先 `mkdir -p customer_file docker/logs/ros2 docker/maps/pcd` |
| `/scan` 卡住、健康监控报 `[FAIL] scan STALE` / `[SAFETY GATE ACTIVE]`，但 Odin 驱动仍在发布点云 | CycloneDDS 大点云（约 500KB/帧、10Hz）经 UDP 分片，内核默认 `net.core.rmem_max=212992` 过小会丢分片。容器 entrypoint 与 `ons2_source_ros2` 会自动将 `net.core.rmem_max` 和 `net.core.wmem_max` 提升到 16MiB（需 compose 保留 `privileged: true` + host 网络；可用 `ROS_UDP_BUF_BYTES` 覆盖）。若容器无权限，请在宿主机持久化 `/etc/sysctl.d/99-ros-udp.conf`：`net.core.rmem_max=16777216`、`net.core.wmem_max=16777216`，重启栈后再运行 |
| 机器人 `exec format error` 或找不到镜像 | 机器人必须使用 `odin-nav:jazzy-arm64`；本地构建后需 `docker save ... \| ssh ... 'gunzip \| docker load'`，或先在机器人上执行 compose build |
| `deploy_arm64.sh` 报 SSH 认证失败 | 默认密码 `123456`，失败会提示输入；也可用 `ROBOT_PASSWORD=...` 或第二参数。注意密码命令行参数会留在 shell 历史 |
| 没有 `qemu-aarch64` | 执行 `docker run --privileged --rm docker.m.daocloud.io/tonistiigi/binfmt --install arm64` |
| `docker compose config` 报错 | 检查 compose 文件挂载路径和目录是否存在；arm64 部署脚本会自动创建远端运行目录 |

## 8. Jetson Orin（arm64）

Orin 宿主机为 Ubuntu 22.04（arm64），使用 arm64 环境镜像 + compose 运行 Ubuntu 24.04 + ROS 2 Jazzy：

| 文件/脚本 | 说明 |
|---|---|
| `docker/Dockerfile.jazzy.arm64` | arm64 纯环境镜像 `odin-nav:jazzy-arm64`；构建时校验目标平台为 arm64 |
| `docker/docker-compose.ros2.arm64.yml` | arm64 compose；挂载源码、`ros2_ws/install`、地图和日志 |
| `scripts/build_arm64.sh` | 本地 x86 交叉编译到 `ros2_ws/install_arm64`；本地镜像缺失/无效时自动构建 |
| `scripts/deploy_arm64.sh` | 密码 SSH 同步 arm64 产物与运行文件到机器人 |

### 8.1 环境镜像

在本地 x86 交叉编译时（脚本会自动检查并按需构建）：

```bash
bash scripts/build_arm64.sh
```

也可以在 Orin 上原生构建环境镜像（首次/依赖变化时）：

```bash
cd /home/ssr/odin-test/Odin-Nav-Stack2
docker compose -f docker/docker-compose.ros2.arm64.yml build
```

默认 `BASE_IMAGE=docker.m.daocloud.io/library/ros:jazzy-ros-base`、`USE_CN_MIRROR=true`。
海外网络可覆盖：

```bash
USE_CN_MIRROR=false BASE_IMAGE=ros:jazzy-ros-base \
  docker compose -f docker/docker-compose.ros2.arm64.yml build
```

PyTorch 默认安装 CPU 版 aarch64 wheel（`--only-binary=torch`，不在板子上编译源码）：`USE_CN_MIRROR=true` 走 SJTU CPU 源，否则走 `download.pytorch.org/whl/cpu`。如需 Jetson GPU torch，传入匹配 JetPack / 容器 Python 3.12 的 wheel 源并建议锁定版本：

```bash
TORCH_INDEX_URL=https://pypi.jetson-ai-lab.io/jp6/cu126 \
TORCH_PACKAGE=torch==2.5.0 \
  docker compose -f docker/docker-compose.ros2.arm64.yml build
```

> 示例地址与版本按 JetPack 版本确认；无匹配 GPU wheel 时默认 CPU torch 也可运行，只是 NeuPAN 推理较慢。

### 8.2 编译与部署

```bash
# 本地 x86：编译一次
bash scripts/build_arm64.sh

# 首次/镜像变化后：传环境镜像到 Orin（可重复执行）
docker save odin-nav:jazzy-arm64 | gzip -1 | \
  ssh ssr@192.168.10.150 'gunzip | docker load'

# 同步编译产物、地图、配置等到 Orin（默认密码 123456）
bash scripts/deploy_arm64.sh 192.168.10.150
```

首次机器人没有源码时，按 [§5.1](#51-首次初始化机器人没有源码没有镜像) 先把源码和 `docker/` 配置同步一次。
注意：`deploy_arm64.sh` 不传环境镜像；它会把远端 `ros2_ws/install` 覆盖为本次 arm64 编译产物，并同步 `scripts/`、`ros2_ws/scripts/` 和 `docker/` 配置（排除 `docker/logs/` 与 `docker/maps/`）。

### 8.3 启动与运行

```bash
# 本地开发机通过 SSH 启动机器人容器（默认密码 123456）
bash scripts/start.sh arm64 192.168.10.150

# 或登录机器人后本机启动
ssh ssr@192.168.10.150
cd /home/ssr/odin-test/Odin-Nav-Stack2
bash scripts/start.sh arm64
```

等价 compose 命令：

```bash
docker compose -f docker/docker-compose.ros2.arm64.yml \
  run --rm --name odin-nav odin-nav
```

容器内：

```bash
bash scripts/ons2_my_robot.sh --map=<你的地图名>
# 或 sw01 profile： bash scripts/ons2_sw01.sh --map=<你的地图名>
tmux attach -t ons2_my_robot \; select-window -t control
```

- 容器无 X 显示，`rviz2` 启动后会以 `exit code -6` 自行退出，**不影响导航栈**；地图/航点可视化用 Foxglove（`ws://<Orin IP>:8765`）或 Web 控制端（`http://<Orin IP>:18090`）。
- Odin1 依赖 `privileged: true` + `/dev/bus/usb` 直通；无硬件可先做冒烟：`bash scripts/ons2_my_robot.sh --map=empty --mock-odin --skip-reloc`。
- 可选 GPU：需 Jetson 宿主机支持 NVIDIA Container Runtime；取消 `docker-compose.ros2.arm64.yml` 中 `runtime: nvidia` 注释，并用 GPU 版 torch 重建环境镜像。
