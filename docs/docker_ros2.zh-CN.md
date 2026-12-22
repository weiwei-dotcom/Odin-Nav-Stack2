# Docker 部署与启动（ROS 2 Jazzy / Ubuntu 24.04）

**中文** | [English](docker_ros2.md)

在**不升级宿主机系统**的前提下，用容器跑完整的 ONS2 ROS 2 栈（Jazzy + NeuPAN）。
适用于宿主机为 Ubuntu 22.04（或其它非 24.04 发行版）、不想在本机装 ROS 2 Jazzy 的场景。
宿主机为 Ubuntu 24.04 且已装 ROS 2 Jazzy 时，可直接按 [01 · 快速开始](usage/01_quick_start.zh-CN.md) 本机运行，无需 Docker。

> 本容器只面向 **x86_64**（ROS 2 Jazzy 官方镜像 + SW01 SDK 的 `x86_64` 库）。
> Jetson（ROS 1 Noetic）请继续使用 [docker/docker-compose.yml](../docker/docker-compose.yml)。

## 0. 文件清单

| 文件 | 作用 |
|---|---|
| `docker/Dockerfile.jazzy` | 构建 `odin-nav:jazzy` 镜像（Ubuntu 24.04 + ROS 2 Jazzy + NeuPAN 依赖 + colcon 编译整个 `ros2_ws`） |
| `docker/docker-compose.ros2.yml` | 运行容器（主机网络、USB 直通、地图与日志挂载） |
| `docker/entrypoint.ros2.sh` | 容器入口：自动 `source /opt/ros/jazzy` 与 `/opt/odin/ros2_ws/install`，默认进入交互 bash |

镜像内的目录结构（与宿主机仓库一一对应）：

| 镜像内路径 | 内容 |
|---|---|
| `/opt/odin` | 仓库根目录（也是容器默认工作目录） |
| `/opt/odin/ros2_ws` | 已 `colcon build --symlink-install` 的工作空间 |
| `/opt/odin/NeuPAN` | 以可编辑方式 `pip install -e` 安装的 NeuPAN |
| `/opt/odin/scripts`、`/opt/odin/robots` | 启动脚本与平台档案 |
| `/opt/odin/ros2_ws/src/map_planner/maps` | 栅格地图目录（**会挂载宿主机同路径**） |
| `/opt/odin/customer_file` | Odin 重定位地图 `.bin` 目录（**会挂载宿主机同路径**） |
| `/root/go2_logs` | `ons2_*.sh` 的运行日志（**挂载到 `docker/logs/ros2`**） |

## 1. 前置条件

- 宿主机已安装 Docker 与 Docker Compose v2（`docker compose version` 可用）。
- 宿主机 USB 权限：容器已使用 `privileged: true` + `/dev/bus/usb` 直通，通常无需配置 udev；
  如希望宿主机自身也能在非 root 下访问 Odin1，按 [README §4.1.2](../README.zh-CN.md#412-odin1-usb-规则) 配置
  `/etc/udev/rules.d/99-odin-usb.rules`。
- 已在宿主机仓库根目录执行过子模块初始化（驱动源码在镜像编译时被复制进去，**必须在 build 之前完成**）：
  ```bash
  git submodule update --init ros2_ws/src/odin_ros_driver
  ```

> 修改了 `ros2_ws`、`scripts`、`NeuPAN` 等源码后，需要重新构建镜像（见 [§6](#6-日常维护与重建)）；
> 仅改 `ros2_ws` 源码时，也可用 §6 的绑定挂载方式只重编译工作空间而不重建镜像。

## 2. 构建镜像

镜像名为 `odin-nav:jazzy`，约 5.8 GB。以下命令均在**仓库根目录**执行。

### 2.1 国内网络（推荐，已实测）

基础镜像走 daocloud，apt / ROS 2 / pip 走清华源，torch CPU 轮子走 SJTU 源：

```bash
docker build -f docker/Dockerfile.jazzy \
  --build-arg BASE_IMAGE=docker.m.daocloud.io/library/ros:jazzy-ros-base \
  --build-arg USE_CN_MIRROR=true \
  -t odin-nav:jazzy .
```

也可以用 compose 构建（`docker-compose.ros2.yml` 已把上面两个参数设为默认值）：

```bash
docker compose -f docker/docker-compose.ros2.yml build
```

耗时参考：apt 依赖层约 1–2 分钟，pip 依赖层约 3–4 分钟，colcon 编译约 1 分钟。

### 2.2 海外网络（官方源）

```bash
docker build -f docker/Dockerfile.jazzy -t odin-nav:jazzy .
```

若使用 compose，把 `docker/docker-compose.ros2.yml` 的 `build.args` 中
`BASE_IMAGE` 改为 `ros:jazzy-ros-base`、`USE_CN_MIRROR` 改为 `"false"`。

### 2.3 构建后验证

```bash
docker images odin-nav:jazzy

docker run --rm odin-nav:jazzy bash -lc '
  python3 -c "import numpy, scipy, cvxpy, sklearn, torch, neupan; \
    print(\"numpy\", numpy.__version__, \"torch\", torch.__version__)"
  ros2 pkg list | grep -E "ons2_bringup|neupan_ros|odin_ros_driver|sw01_ros_control|atomic_move|map_planner"
'
```

预期输出中 `numpy` 为 **1.26.4**（必须 `< 2`，见 [§7 常见问题](#7-常见问题)），
且能看到 `ons2_bringup`、`neupan_ros`、`sw01_ros_control` 等包。

### 2.4 依赖版本锁定（不要随意放开）

| 包 | 版本 | 原因 |
|---|---|---|
| numpy | 1.26.4 | 与 ROS 2 Jazzy 系统 `cv_bridge` 的 ABI 兼容 |
| scipy | 1.13.0 | 与 numpy 1.26 兼容，NeuPAN 要求 `scipy<=1.13.0` |
| cvxpy | 1.7.5 | 1.8+ 强制要求 `numpy>=2`，会拖垮依赖解析（Py3.12 下回退到源码编译并失败） |
| cvxpylayers | 1.0.4 | 要求 `cvxpy>=1.7.4`，同时兼容 numpy 1.x |
| torch | 2.16.0+cpu | CPU 版本，避免大体积 CUDA 依赖 |
| setuptools | 79.x（`<80`） | `colcon-core` 要求 `setuptools<80` |

这些约束写在 `docker/Dockerfile.jazzy` 的 `/tmp/constraints.txt` 中。

## 3. 准备地图目录

`scripts/ons2_sw01.sh` 读取的是仓库内固定路径，容器通过挂载把它们映射到宿主机：

| 内容 | 宿主机路径（相对仓库根） | 容器内路径 | 说明 |
|---|---|---|---|
| 栅格地图 `<name>.yaml` + `<name>.pgm` | `ros2_ws/src/map_planner/maps/` | 同左 | `--map=<name>` 使用；**须保留仓库自带的 `empty.yaml` / `empty.pgm`**（无图导航用） |
| Odin 重定位地图 `<name>.bin` | `customer_file/` | `/opt/odin/customer_file/` | 与栅格地图同名 |
| 运行日志 | `docker/logs/ros2/` | `/root/go2_logs/` | `ons2_sw01.sh` 各窗口的 `tee` 日志 |
| 点云等处理中间文件 | `docker/maps/pcd/` | `/opt/odin/maps/pcd/` | 可选 |

首次使用先创建宿主机目录：

```bash
mkdir -p customer_file docker/logs/ros2 docker/maps/pcd
```

放入地图后，用 `--map=<name>` 选择。例如：

```text
ros2_ws/src/map_planner/maps/site_a.yaml
ros2_ws/src/map_planner/maps/site_a.pgm
customer_file/site_a.bin
```

> 每次启动 `ons2_sw01.sh` 时，脚本会自动改写**容器内**的
> `/opt/odin/ros2_ws/src/odin_ros_driver/config/control_command.yaml`
> 中的 `relocalization_map_abs_path`。该文件在镜像层内，容器退出即自动还原，无需手动维护。

## 4. 启动容器

> **重要：导航栈运行在容器内的 tmux 会话里，容器退出则全部进程终止。**
> 所以请先进入一个交互式容器 shell，再在容器内启动 / 停止导航栈；
> 不要用 `docker run ... bash scripts/ons2_sw01.sh` 这种一次性命令。

### 4.1 方式 A：compose（推荐）

```bash
# 进入容器（entrypoint 会自动 source ROS 2 环境；默认工作目录 /opt/odin）
docker compose -f docker/docker-compose.ros2.yml run --rm odin-nav
```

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
  --name odin-nav-jazzy \
  --network host \
  --privileged \
  -v /dev/bus/usb:/dev/bus/usb \
  -e ROS_DOMAIN_ID=98 \
  -v "$PWD/ros2_ws/src/map_planner/maps:/opt/odin/ros2_ws/src/map_planner/maps" \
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
容器退出后镜像层内的修改自动丢弃。

建图过程中可用 Foxglove（`ws://<宿主机IP>:8765`）或 rosbridge（`ws://<宿主机IP>:9090`）观察点云与轨迹。

建图完成后，在**另一个容器内 shell**（需自行 `source`，见 §4.8）执行保存命令：

```bash
source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash
export ROS_DOMAIN_ID=98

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
docker exec -it <container> bash -lc '
  source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash
  export ROS_DOMAIN_ID=98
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
  python3 -m web_console.run --port 18090
  ```
  然后浏览器打开 `http://<宿主机IP>:18090`。详见 [Web 控制端指南](web_console.zh-CN.md)。
- **Foxglove（`:8765`）** / **rosbridge（`:9090`）**：由 `ons2_sw01.sh` 自动拉起，
  连接 `ws://<宿主机IP>:8765`（Foxglove WebSocket）或 `ws://<宿主机IP>:9090`（rosbridge）。

### 4.8 关于 `docker exec` 里的环境

`entrypoint.ros2.sh` 的 `source` 只作用于容器主进程及其子进程。
通过 `docker exec` 新开的 shell **不会**自动加载 ROS 2 环境，需要先执行：

```bash
source /opt/ros/jazzy/setup.bash
source /opt/odin/ros2_ws/install/setup.bash
export ROS_DOMAIN_ID=98
```

## 5. 一次完整操作示例

```bash
cd ~/Odin-Nav-Stack2

# 1) 准备目录与地图（示例地图名 site_a）
mkdir -p customer_file docker/logs/ros2 docker/maps/pcd
cp /path/to/site_a.yaml ros2_ws/src/map_planner/maps/
cp /path/to/site_a.pgm  ros2_ws/src/map_planner/maps/
cp /path/to/site_a.bin  customer_file/

# 2) 构建镜像（只需一次）
docker build -f docker/Dockerfile.jazzy \
  --build-arg BASE_IMAGE=docker.m.daocloud.io/library/ros:jazzy-ros-base \
  --build-arg USE_CN_MIRROR=true -t odin-nav:jazzy .

# 3) 进容器
docker compose -f docker/docker-compose.ros2.yml run --rm odin-nav

# ---- 以下在容器内 ----
bash scripts/ons2_sw01.sh --map=site_a     # 通过闸门后自动拉起全栈
tmux attach -t ons2_sw01 \; select-window -t control   # 交互控制台
# ... 发送任务 ...
bash scripts/ons2_sw01_stop.sh             # 停止全栈
exit                                       # 退出容器
```

## 6. 日常维护与重建

```bash
# 重新构建镜像（源码/依赖有变化时；已缓存层会复用）
docker compose -f docker/docker-compose.ros2.yml build

# 查看容器日志/镜像占用
docker ps -a
docker images odin-nav:jazzy

# 清理镜像（需要时）
docker rmi odin-nav:jazzy
```

- 只改了**地图**：无需重建镜像，重启 `ons2_sw01.sh` 即可。
- 改了 **ROS 2 源码 / 脚本 / NeuPAN / `docker/Dockerfile.jazzy`**：需重新 `build`。
- 开发期推荐用**绑定挂载**把构建产物输出到宿主机（无需重建 5.8 GB 镜像）：

  ```bash
  mkdir -p ros2_ws/build ros2_ws/install
  docker run --rm \
    -v "$PWD/ros2_ws/build:/opt/odin/ros2_ws/build" \
    -v "$PWD/ros2_ws/install:/opt/odin/ros2_ws/install" \
    odin-nav:jazzy bash -lc \
      'source /opt/ros/jazzy/setup.bash && cd /opt/odin/ros2_ws && colcon build --symlink-install --cmake-args -DBUILD_SYSTEM=ROS2'
  ```

  - 镜像提供 ROS 2 Jazzy 环境与 `/opt/odin/ros2_ws/src` 源码副本，`colcon` 产物写到挂载的宿主机 `ros2_ws/build`、`ros2_ws/install`；重复执行可增量编译。
  - 想编译宿主机修改的源码，追加 `-v "$PWD/ros2_ws/src:/opt/odin/ros2_ws/src"`。
  - `--symlink-install` 生成的符号链接指向容器内绝对路径 `/opt/odin/...`，在宿主机上会悬空，仅适合查看/备份，不能直接在宿主机 `source` 运行。
  - 产物属主为 root，可执行 `sudo chown -R $USER:$USER ros2_ws/build ros2_ws/install`。
  - `docker-compose.ros2.yml` 默认不挂载 `build` / `install`，日常运行仍使用镜像内那份产物；如需在容器中使用宿主机产物，请自行追加 volume。

## 7. 常见问题

| 现象 | 原因 / 解决 |
|---|---|
| 构建时 pip 反复回溯并尝试编译 `scikit-learn` 源码，报 `pkgutil.ImpImporter` | 没有约束 `numpy<2` / `cvxpy<1.8`。必须保留 Dockerfile 中的 `/tmp/constraints.txt`（`numpy<2, scipy==1.13.0, cvxpy==1.7.5, cvxpylayers==1.0.4, setuptools<80`） |
| 构建时 `download.pytorch.org` 超时 | 使用 `USE_CN_MIRROR=true`（走 SJTU 的 torch CPU 轮子源）与 daocloud 基础镜像 |
| 构建时 apt 很慢或 `packages.ros.org` 超时 | 使用 `USE_CN_MIRROR=true`；它会把 Ubuntu、ROS 2（`/usr/share/ros-apt-source/ros2.sources`）与 pip 都切到清华源 |
| `ModuleNotFoundError: No module named 'tkinter'`（导入 `neupan` 时） | 镜像已安装 `python3-tk`；若你改动了基础镜像，请确保保留该包 |
| `import neupan` 正常但 numpy 变成 2.x | 不要放开 `numpy<2` 约束；可执行 `docker run --rm odin-nav:jazzy python3 -c "import numpy; print(numpy.__version__)"` 检查（应为 1.26.4） |
| 启动 `ons2_sw01.sh` 后退出容器，栈全没了 | 栈跑在容器内的 tmux 里，容器退出即终止。请使用交互式容器（§4.1），先 `stop` 再 `exit` |
| `docker exec` 进容器后 `ros2: command not found` | 新 shell 不会自动 source（§4.8），手动 `source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash` |
| 无图导航报找不到 `empty.yaml` / `empty.pgm` | 挂载地图目录时用宿主机仓库的 `ros2_ws/src/map_planner/maps`（自带 `empty.*`），不要挂到空目录覆盖它 |
| `[FAIL] odin driver process not found` | 先看 `odin` 窗口输出（`tmux capture-pane -p -t ons2_sw01:odin \| tail`）：① 报 `package 'rviz2' not found` → 镜像已补装 `ros-jazzy-rviz2`，需重新 `build`；② 已安装 `rviz2` 但主机 `lsusb` 看不见 Odin1（应出现 `2207:0019`）→ 设备未接入/未直通，请插好设备或先用 `--mock-odin` |
| `[ERROR] [rviz2-5]: process has died ... exit code -6` | 容器无 X 显示，rviz2 会自行退出，不影响其他节点；可忽略 |
| 提示 `WARN: map file not found: .../map_opt.yaml`，或 `--map=""` 直接失败 | 不传 `--map` 时默认地图名为 `map_opt`（仓库不自带）；测无图请用 `--map=empty` 或 `scripts/ons2_sw01_mapless.sh`，真实导航传 `--map=<你的地图名>` |
| 更换 `--map=NAME` 后重定位地图路径不对 | 每次启动脚本会自动重写容器内 `control_command.yaml` 的 `relocalization_map_abs_path`；重启脚本即可（容器退出后修改自动丢弃） |
| 容器内访问不到 Odin1 | 确认 `docker-compose.ros2.yml` 的 `privileged: true` 与 `/dev/bus/usb` 保留；宿主机 `lsusb` 应能看到设备（VID `2207`、PID `0019`） |
| 想用 GPU | 需要宿主机安装 NVIDIA Container Toolkit；取消 `docker-compose.ros2.yml` 中 `runtime: nvidia` 与 `NVIDIA_VISIBLE_DEVICES` 注释，并重新安装 GPU 版 torch（镜像默认 CPU 版） |
| 宿主机重启后容器/栈 | 容器不会自启（`--rm` 一次性）。需要常驻可自行改为 `docker compose up -d` 并配合 systemd，或直接在宿主机（Ubuntu 24.04）原生部署 |
| `docker compose config` 报错或挂载目录权限 | 先执行 §3 的 `mkdir -p customer_file docker/logs/ros2 docker/maps/pcd`，避免 Docker 以 root 自动创建缺失目录 |
