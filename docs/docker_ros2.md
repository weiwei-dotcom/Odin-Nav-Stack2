# Docker Deployment and Startup (ROS 2 Jazzy / Ubuntu 24.04)

[中文](docker_ros2.zh-CN.md) | **English**

Run the full ONS2 ROS 2 stack (Jazzy + NeuPAN) in a container **without upgrading the host OS**.
This is intended for hosts on Ubuntu 22.04 (or any non-24.04 distro) that do not want a local ROS 2 Jazzy install.
On Ubuntu 24.04 with native ROS 2 Jazzy you can skip Docker and follow the
[01 · Quick Start](usage/01_quick_start.md) instead.

> The container targets **x86_64** only (official ROS 2 Jazzy image + the `x86_64` SW01 SDK).
> For Jetson (ROS 1 Noetic) keep using [docker/docker-compose.yml](../docker/docker-compose.yml).

## 0. Files

| File | Purpose |
|---|---|
| `docker/Dockerfile.jazzy` | Builds `odin-nav:jazzy` (Ubuntu 24.04 + ROS 2 Jazzy + NeuPAN deps + `colcon build` of the whole `ros2_ws`) |
| `docker/docker-compose.ros2.yml` | Runs the container (host network, USB passthrough, map and log mounts) |
| `docker/entrypoint.ros2.sh` | Entrypoint: sources `/opt/ros/jazzy` and `/opt/odin/ros2_ws/install`, drops into an interactive bash by default |

In-image layout:

| Path in image | Content |
|---|---|
| `/opt/odin` | Repository root (also the container working directory) |
| `/opt/odin/ros2_ws` | Workspace built with `colcon build --symlink-install` |
| `/opt/odin/NeuPAN` | NeuPAN installed editable (`pip install -e`) |
| `/opt/odin/scripts`, `/opt/odin/robots` | Launch scripts and robot profiles |
| `/opt/odin/ros2_ws/src/map_planner/maps` | Grid maps (**bind-mounted from the host at the same path**) |
| `/opt/odin/customer_file` | Odin relocalization maps `.bin` (**bind-mounted from the host at the same path**) |
| `/root/go2_logs` | `ons2_*.sh` logs (**mounted to `docker/logs/ros2`**) |

## 1. Prerequisites

- Docker with Compose v2 (`docker compose version`).
- USB access: the container uses `privileged: true` plus `/dev/bus/usb` passthrough, so host udev rules are
  usually optional. For non-root Odin1 access on the host, add
  `/etc/udev/rules.d/99-odin-usb.rules` as described in [README §4.1.2](../README.zh-CN.md#412-odin1-usb-规则).
- Submodules initialized **before** building (driver sources are copied into the image at build time):
  ```bash
  git submodule update --init ros2_ws/src/odin_ros_driver
  ```

> After changing `ros2_ws`, `scripts` or `NeuPAN` sources, rebuild the image (see [§6](#6-maintenance-and-rebuild));
> for `ros2_ws`-only changes you can also re-run the bind-mount build in §6 without rebuilding the image.

## 2. Build the Image

Image name: `odin-nav:jazzy` (~5.8 GB). Run all commands from the repository root.

### 2.1 China network (recommended, tested)

Base image via daocloud; apt / ROS 2 / pip via Tsinghua mirror; torch CPU wheels via SJTU:

```bash
docker build -f docker/Dockerfile.jazzy \
  --build-arg BASE_IMAGE=docker.m.daocloud.io/library/ros:jazzy-ros-base \
  --build-arg USE_CN_MIRROR=true \
  -t odin-nav:jazzy .
```

Or through Compose (both build args are already the defaults in `docker-compose.ros2.yml`):

```bash
docker compose -f docker/docker-compose.ros2.yml build
```

### 2.2 Official sources

```bash
docker build -f docker/Dockerfile.jazzy -t odin-nav:jazzy .
```

When using Compose, change `BASE_IMAGE` to `ros:jazzy-ros-base` and `USE_CN_MIRROR` to `"false"`.

### 2.3 Verify

```bash
docker images odin-nav:jazzy

docker run --rm odin-nav:jazzy bash -lc '
  python3 -c "import numpy, scipy, cvxpy, sklearn, torch, neupan; \
    print(\"numpy\", numpy.__version__, \"torch\", torch.__version__)"
  ros2 pkg list | grep -E "ons2_bringup|neupan_ros|odin_ros_driver|sw01_ros_control|atomic_move|map_planner"
'
```

`numpy` must be **1.26.4** (`< 2`, see [§7](#7-troubleshooting)).

### 2.4 Pinned dependency versions (do not relax)

| Package | Version | Why |
|---|---|---|
| numpy | 1.26.4 | ROS 2 Jazzy system `cv_bridge` ABI compatibility |
| scipy | 1.13.0 | Compatible with numpy 1.26; NeuPAN requires `scipy<=1.13.0` |
| cvxpy | 1.7.5 | 1.8+ forces `numpy>=2`, which breaks resolution on Python 3.12 |
| cvxpylayers | 1.0.4 | Requires `cvxpy>=1.7.4` while staying numpy 1.x compatible |
| torch | 2.16.0+cpu | CPU build, avoids huge CUDA deps |
| setuptools | 79.x (`<80`) | `colcon-core` requires `setuptools<80` |

These constraints live in `/tmp/constraints.txt` inside `docker/Dockerfile.jazzy`.

## 3. Prepare Map Directories

The launch script reads fixed paths inside the repository root, which the container bind-mounts from the host:

| Content | Host path (repo root) | In-container path | Notes |
|---|---|---|---|
| Grid map `<name>.yaml` + `<name>.pgm` | `ros2_ws/src/map_planner/maps/` | same | used by `--map=<name>`; **keep the bundled `empty.yaml` / `empty.pgm`** (for mapless mode) |
| Odin relocalization map `<name>.bin` | `customer_file/` | `/opt/odin/customer_file/` | same name as the grid map |
| Logs | `docker/logs/ros2/` | `/root/go2_logs/` | `tee` logs of each `ons2_sw01.sh` window |
| Point-cloud intermediates | `docker/maps/pcd/` | `/opt/odin/maps/pcd/` | optional |

Create host directories first:

```bash
mkdir -p customer_file docker/logs/ros2 docker/maps/pcd
```

Example layout:

```text
ros2_ws/src/map_planner/maps/site_a.yaml
ros2_ws/src/map_planner/maps/site_a.pgm
customer_file/site_a.bin
```

> On every run, `ons2_sw01.sh` rewrites `relocalization_map_abs_path` inside the **in-container**
> `/opt/odin/ros2_ws/src/odin_ros_driver/config/control_command.yaml`.
> The change lives in the container layer and disappears when the container exits.

## 4. Start the Container

> **The navigation stack runs in a tmux session inside the container; exiting the container kills it.**
> Open an interactive container shell first, then start/stop the stack from inside.
> Do not use a one-shot `docker run ... bash scripts/ons2_sw01.sh` command.

### 4.1 Option A: Compose (recommended)

```bash
# Entrypoint sources the ROS 2 environment; working directory is /opt/odin
docker compose -f docker/docker-compose.ros2.yml run --rm odin-nav
```

Inside the container:

```bash
bash scripts/ons2_sw01.sh --map=site_a
```

- Gate output appears in this terminal; long-running nodes live in tmux session `ons2_sw01`
  (windows: `odin / map_server / sw01 / mission / atomic / waypoint / rosbridge / foxglove / health / control`).
- Attach / detach: `tmux attach -t ons2_sw01` (detach with Ctrl-b then d).
- Stop: `bash scripts/ons2_sw01_stop.sh`, then `exit` to remove the container.

### 4.2 Option B: docker run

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

Then run `bash scripts/ons2_sw01.sh --map=site_a` inside.

### 4.3 Mapless navigation

```bash
bash scripts/ons2_sw01_mapless.sh
```

Uses the bundled `ros2_ws/src/map_planner/maps/empty.yaml/.pgm`; `--map` is not accepted.

Hardware-free smoke test:

```bash
bash scripts/ons2_sw01_mapless.sh --mock-odin --skip-reloc
```

### 4.4 Hardware-free smoke test

Without Odin1 or a chassis attached, start the stack with a mock Odin node (verified to bring up the full stack):

```bash
bash scripts/ons2_sw01.sh --map=empty --mock-odin --skip-reloc
```

- `--mock-odin` substitutes `ros2_ws/scripts/mock_odin_driver.py`.
- `--skip-reloc` skips the relocalization gate (bench tests only; **never for real navigation**).
- `--map=empty` picks the bundled blank map; without `--map` the script defaults to `map_opt` and prints a
  `map file not found: .../map_opt.yaml` warning (harmless).
- `sw01_ros_control` may keep logging reconnect attempts without a chassis — expected.

### 4.5 Sending missions

Use the `control` tmux window (runs `test_nav_control_ros2.py --allow-motion`):

```bash
tmux attach -t ons2_sw01 \; select-window -t control
```

or from a fresh shell:

```bash
docker exec -it <container> bash -lc '
  source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash
  export ROS_DOMAIN_ID=98
  python3 /opt/odin/ros2_ws/scripts/test_nav_control_ros2.py --allow-motion
'
```

See [01 · Quick Start §4](usage/01_quick_start.md#4-sending-missions--interactive-console) for services and examples.

### 4.6 Web console and Foxglove

The container uses `network_mode: host`, so container ports are directly reachable on the host:

- Web console (`:18090`): `python3 -m web_console.run --port 18090` inside the container, then open
  `http://<host-ip>:18090` (see [Web Console guide](web_console.md)).
- Foxglove (`:8765`) and rosbridge (`:9090`) are started by `ons2_sw01.sh`; connect to
  `ws://<host-ip>:8765` / `ws://<host-ip>:9090`.

### 4.7 Environment inside `docker exec`

New shells created by `docker exec` do **not** inherit the entrypoint's `source`; run:

```bash
source /opt/ros/jazzy/setup.bash
source /opt/odin/ros2_ws/install/setup.bash
export ROS_DOMAIN_ID=98
```

## 5. End-to-end Example

```bash
cd ~/Odin-Nav-Stack2

mkdir -p customer_file docker/logs/ros2 docker/maps/pcd
cp /path/to/site_a.yaml ros2_ws/src/map_planner/maps/
cp /path/to/site_a.pgm  ros2_ws/src/map_planner/maps/
cp /path/to/site_a.bin  customer_file/

docker build -f docker/Dockerfile.jazzy \
  --build-arg BASE_IMAGE=docker.m.daocloud.io/library/ros:jazzy-ros-base \
  --build-arg USE_CN_MIRROR=true -t odin-nav:jazzy .

docker compose -f docker/docker-compose.ros2.yml run --rm odin-nav
# inside the container:
bash scripts/ons2_sw01.sh --map=site_a
tmux attach -t ons2_sw01 \; select-window -t control
bash scripts/ons2_sw01_stop.sh
exit
```

## 6. Maintenance and Rebuild

```bash
docker compose -f docker/docker-compose.ros2.yml build   # rebuild image (cached layers reused)
docker ps -a
docker images odin-nav:jazzy
docker rmi odin-nav:jazzy                                 # cleanup when needed
```

- Map-only changes: no rebuild; just restart `ons2_sw01.sh`.
- Changes to ROS 2 sources, scripts, NeuPAN or the Dockerfile: rebuild.
- For live development, prefer **bind-mounting** `build` / `install` to the host (no 5.8 GB image rebuild):

  ```bash
  mkdir -p ros2_ws/build ros2_ws/install
  docker run --rm \
    -v "$PWD/ros2_ws/build:/opt/odin/ros2_ws/build" \
    -v "$PWD/ros2_ws/install:/opt/odin/ros2_ws/install" \
    odin-nav:jazzy bash -lc \
      'source /opt/ros/jazzy/setup.bash && cd /opt/odin/ros2_ws && colcon build --symlink-install --cmake-args -DBUILD_SYSTEM=ROS2'
  ```

  - The image supplies ROS 2 Jazzy and the source copy at `/opt/odin/ros2_ws/src`; build output lands in the host's `ros2_ws/build` and `ros2_ws/install`, and repeat runs are incremental.
  - To build host-side source changes, add `-v "$PWD/ros2_ws/src:/opt/odin/ros2_ws/src"`.
  - `--symlink-install` symlinks point to absolute container paths (`/opt/odin/...`) and dangle on the host; they are for inspection/backup only.
  - Output is owned by root; run `sudo chown -R $USER:$USER ros2_ws/build ros2_ws/install` if needed.
  - `docker-compose.ros2.yml` does not mount `build` / `install`; normal runs still use the image copy unless you add the volumes yourself.

## 7. Troubleshooting

| Symptom | Cause / Fix |
|---|---|
| pip backtracks and compiles `scikit-learn` from source (`pkgutil.ImpImporter` errors) | Missing `numpy<2` / `cvxpy<1.8` constraints. Keep `/tmp/constraints.txt` from the Dockerfile |
| `download.pytorch.org` times out during build | Use `USE_CN_MIRROR=true` (SJTU torch CPU wheels) and the daocloud base image |
| apt very slow or `packages.ros.org` timing out | Use `USE_CN_MIRROR=true`; it rewrites Ubuntu, ROS 2 (`/usr/share/ros-apt-source/ros2.sources`) and pip to Tsinghua |
| `ModuleNotFoundError: No module named 'tkinter'` when importing `neupan` | `python3-tk` is installed in the image; keep it if you change the base image |
| numpy becomes 2.x after custom changes | Do not relax `numpy<2`; check with `docker run --rm odin-nav:jazzy python3 -c "import numpy; print(numpy.__version__)"` (expect 1.26.4) |
| Stack dies as soon as the container exits | The stack lives in the container's tmux session. Use an interactive container (§4.1) and `stop` before `exit` |
| `ros2: command not found` in `docker exec` | New shells are not pre-sourced (§4.7) |
| Mapless mode cannot find `empty.yaml` / `empty.pgm` | Mount the repository's `ros2_ws/src/map_planner/maps` (it ships `empty.*`); do not shadow it with an empty dir |
| `[FAIL] odin driver process not found` | Check the `odin` window (`tmux capture-pane -p -t ons2_sw01:odin \| tail`): ① `package 'rviz2' not found` → the image now installs `ros-jazzy-rviz2`, rebuild it; ② with rviz2 installed, `lsusb` on the host shows no Odin1 (`2207:0019`) → device not plugged/passthrough; connect it or use `--mock-odin` first |
| `[ERROR] [rviz2-5]: process has died ... exit code -6` | No X display in the container; rviz2 exits on its own and other nodes keep running — harmless |
| `WARN: map file not found: .../map_opt.yaml`, or `--map=""` fails | Without `--map` the default is `map_opt` (not shipped); for bench tests use `--map=empty` or `scripts/ons2_sw01_mapless.sh`, for real navigation pass `--map=<name>` |
| Wrong relocalization path after swapping `--map=NAME` | The script rewrites `relocalization_map_abs_path` in the container's `control_command.yaml` on each start; restart the script |
| Odin1 not visible in the container | Keep `privileged: true` and `/dev/bus/usb`; `lsusb` on the host should show VID `2207`, PID `0019` |
| Want GPU | Install NVIDIA Container Toolkit on the host, uncomment `runtime: nvidia` / `NVIDIA_VISIBLE_DEVICES` in the compose file, and install a CUDA torch build (the image ships CPU torch) |
| After host reboot | The container does not auto-start (`--rm`). Use `docker compose up -d` with systemd, or deploy natively on Ubuntu 24.04 |
| Missing mount dirs created as root / permissions | Run the `mkdir -p` from §3 first |
