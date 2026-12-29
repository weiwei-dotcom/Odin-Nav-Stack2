# Docker Deployment and Startup (ROS 2 Jazzy / Ubuntu 24.04)

[中文](docker_ros2.zh-CN.md) | **English**

Run the full ONS2 ROS 2 stack (Jazzy + NeuPAN) in a container **without upgrading the host OS**.
This is intended for hosts on Ubuntu 22.04 (or any non-24.04 distro) that do not want a local ROS 2 Jazzy install.
On Ubuntu 24.04 with native ROS 2 Jazzy you can skip Docker and follow the
[01 · Quick Start](usage/01_quick_start.md) instead.

> x86_64 uses `docker/Dockerfile.jazzy` + `docker/docker-compose.ros2.yml` (ROS 2 Jazzy environment + the `x86_64` SW01 SDK).
> **Jetson Orin (Ubuntu 22.04 / arm64)** uses `docker/Dockerfile.jazzy.arm64` + `docker/docker-compose.ros2.arm64.yml` (see [§8](#8-jetson-orin-arm64)).
> For Jetson (ROS 1 Noetic) keep using [docker/docker-compose.yml](../docker/docker-compose.yml).

## 0. Files and Architecture

The images are **environment-only**: they contain build/runtime dependencies but **no project source and no `ros2_ws/install` artifacts**. Source, compiled artifacts, maps and configs are bind-mounted by compose at runtime.

| File | Purpose |
|---|---|
| `docker/Dockerfile.jazzy` | Builds x86 environment image `odin-nav:jazzy` |
| `docker/docker-compose.ros2.yml` | Runs x86 container (mounts source, `ros2_ws/install`, maps, configs and logs) |
| `docker/Dockerfile.jazzy.arm64` | Builds arm64 environment image `odin-nav:jazzy-arm64` for Jetson Orin |
| `docker/docker-compose.ros2.arm64.yml` | Runs arm64 container |
| `docker/entrypoint.ros2.sh` | Entrypoint: sources ROS 2 and mounted `install/setup.bash` |
| `scripts/build_x86.sh` | Auto-detects/builds x86 environment image and compiles `ros2_ws` to `ros2_ws/install` |
| `scripts/build_arm64.sh` | Cross-compiles arm64 `ros2_ws` to `ros2_ws/install_arm64` on x86; auto-builds arm64 environment image when missing/invalid |
| `scripts/build_image.sh` | Builds environment images only: `x86` / `arm64` / `all`, with `--no-cache`, `--tag`, `--base-image`, torch source options |
| `scripts/deploy_arm64.sh` | Syncs arm64 artifacts and runtime files to the robot over SSH/rsync |
| `scripts/start.sh` | Unified Docker startup: x86 local / arm64 local / arm64 remote SSH |

In-container paths (bind-mounted from the host repository):

| Path in container | Host source | Notes |
|---|---|---|
| `/opt/odin` | working directory | repository root |
| `/opt/odin/ros2_ws/install` | `ros2_ws/install` | compiled artifacts; on arm64 synced from `install_arm64` by `deploy_arm64.sh` |
| `/opt/odin/ros2_ws/src` | `ros2_ws/src` | includes `map_planner/maps`, launch files, `control_command.yaml` |
| `/opt/odin/ros2_ws/scripts` | `ros2_ws/scripts` | helper scripts |
| `/opt/odin/NeuPAN`, `scripts`, `robots`, `web_console`, `sru`, `perception` | same-named repo dirs | source/config/launch scripts |
| `/opt/odin/customer_file` | `customer_file` | Odin relocalization `.bin` maps |
| `/root/go2_logs` | `docker/logs/ros2` | `ons2_*.sh` logs |
| `/opt/odin/maps/pcd` | `docker/maps/pcd` | point-cloud intermediates |

> The container name is unified as `odin-nav` (`container_name: odin-nav`). `docker compose run` creates a one-off container and ignores `container_name`, so pass `--name odin-nav` when using `run`.

## 1. Prerequisites

- Docker and Compose v2 (`docker compose version`).
- USB access: the container uses `privileged: true` + `/dev/bus/usb`; host udev rules for Odin1 are described in [README §4.1.2](../README.zh-CN.md#412-odin1-usb-规则).
- Initialize the driver submodule **before compiling `ros2_ws`**:
  ```bash
  git submodule update --init ros2_ws/src/odin_ros_driver
  ```
- Prepare maps locally (not normally included in the source tree):
  - Grid maps: `ros2_ws/src/map_planner/maps/<name>.yaml`, `<name>.pgm` (keep `empty.yaml` / `empty.pgm`)
  - Relocalization map: `customer_file/<name>.bin`
- Only for arm64 cross-build/deploy:
  - Local qemu binfmt: `/proc/sys/fs/binfmt_misc/qemu-aarch64`; if missing:
    ```bash
    docker run --privileged --rm docker.m.daocloud.io/tonistiigi/binfmt --install arm64
    ```
  - SSH connectivity to the robot (default user `ssr`, default password `123456`; the script prompts for a password if authentication fails). The robot needs Docker, `rsync`, and project directory `/home/ssr/odin-test/Odin-Nav-Stack2`.

> Changing source no longer requires rebuilding the environment image; rebuild it only when the Dockerfile or system/Python dependencies change.

## 2. Environment Images and Compilation

### 2.1 x86 Environment Image and Build

The script auto-detects/builds the image, fixes ownership, and compiles incrementally:

```bash
bash scripts/build_x86.sh
```

Behavior:
1. Checks that local `odin-nav:jazzy` exists, is `amd64`, and has label `org.ons2.env_only=true`.
2. If not, builds the environment image with `docker/Dockerfile.jazzy`.
3. Fixes historical root-owned files in `build`/`install`/`log`.
4. Starts the build container mounting `NeuPAN`, `sru`, `ros2_ws/src`, `build`, `install`, `log`, and runs incremental `colcon build`.

Output: `ros2_ws/install/`.

Optional manual image build (China mirrors):

```bash
docker build -f docker/Dockerfile.jazzy \
  --build-arg BASE_IMAGE=docker.m.daocloud.io/library/ros:jazzy-ros-base \
  --build-arg USE_CN_MIRROR=true \
  -t odin-nav:jazzy .
```

Verify the image:

```bash
docker image inspect --format '{{.Architecture}} {{ index .Config.Labels "org.ons2.env_only" }}' odin-nav:jazzy
# expected: amd64 true

docker run --rm \
  -v "$PWD/NeuPAN:/opt/odin/NeuPAN:ro" \
  odin-nav:jazzy bash -lc '
  python3 -c "import numpy, scipy, cvxpy, cvxpylayers, sklearn, torch, neupan; \
    print(\"numpy\", numpy.__version__, \"torch\", torch.__version__)"
'
```

`numpy` must be **1.26.4** (`< 2`, see [§7](#7-troubleshooting)). The environment image has no `ros2_ws/install`; `ros2 pkg list` only shows project packages after mounting `ros2_ws/install`.

### 2.2 arm64 Environment Image and Cross-Compile

On the local x86 host:

```bash
bash scripts/build_arm64.sh
```

Behavior:
1. Checks qemu-aarch64 binfmt.
2. Checks local `odin-nav:jazzy-arm64` exists and is `arm64` with `org.ons2.env_only=true`; otherwise builds it with `docker/Dockerfile.jazzy.arm64`.
3. Fixes historical root-owned files in `build_arm64`/`install_arm64`/`log_arm64`.
4. Runs the build container with `--platform linux/arm64`, mounting `NeuPAN`, `sru`, `ros2_ws/src`, `build_arm64`, `install_arm64`, `log_arm64`, and runs incremental `colcon build`.

Output: `ros2_ws/install_arm64/`.

> qemu emulation makes the first arm64 start/build slow; later runs reuse `build_arm64`/`install_arm64`. The script bypasses the image entrypoint to avoid loading the existing install twice; colcon's live status line is enabled by TTY.

### 2.3 Pinned dependency versions (do not relax)

| Package | Version | Why |
|---|---|---|
| numpy | 1.26.4 | ROS 2 Jazzy system `cv_bridge` ABI compatibility |
| scipy | 1.13.0 | Compatible with numpy 1.26; NeuPAN requires `scipy<=1.13.0` |
| cvxpy | 1.7.5 | 1.8+ forces `numpy>=2`, which breaks resolution on Python 3.12 |
| cvxpylayers | 1.0.4 | Requires `cvxpy>=1.7.4` while staying numpy 1.x compatible |
| torch | 2.16.0+cpu | CPU build, avoids huge CUDA deps |
| setuptools | 79.x (`<80`) | `colcon-core` requires `setuptools<80` |

These constraints live in `/tmp/constraints.txt` inside `docker/Dockerfile.jazzy`.

## 3. Maps and Configuration

The `scripts/ons2_*.sh` scripts read fixed paths inside the repository; the container bind-mounts them from the host:

| Content | Host path (repo root) | In-container path | Notes |
|---|---|---|---|
| Grid map `<name>.yaml` + `<name>.pgm` | `ros2_ws/src/map_planner/maps/` | same | used by `--map=<name>`; **keep the bundled `empty.yaml` / `empty.pgm`** (for mapless mode) |
| Odin relocalization map `<name>.bin` | `customer_file/` | `/opt/odin/customer_file/` | same name as the grid map |
| Logs | `docker/logs/ros2/` | `/root/go2_logs/` | `tee` logs of each `ons2_*.sh` window |
| Point-cloud intermediates | `docker/maps/pcd/` | `/opt/odin/maps/pcd/` | optional |

For local x86 compose, create directories first:

```bash
mkdir -p customer_file docker/logs/ros2 docker/maps/pcd
```

Example layout:

```text
ros2_ws/src/map_planner/maps/site_a.yaml
ros2_ws/src/map_planner/maps/site_a.pgm
customer_file/site_a.bin
```

> On every run, `ons2_*.sh` rewrites `relocalization_map_abs_path` in
> `/opt/odin/ros2_ws/src/odin_ros_driver/config/control_command.yaml`.
> Since `ros2_ws/src` is bind-mounted from the host, runtime edits are written back to the host source tree; check the file before committing if you do not want those edits.
> When deploying to arm64, `deploy_arm64.sh` syncs `ros2_ws/src` (including maps/config) and `customer_file`; prepare maps locally first.

## 4. Start the Container

> **The navigation stack runs in a tmux session inside the container; exiting the container kills it.**
> Open an interactive container shell first, then start/stop the stack from inside.
> Do not use a one-shot `docker run ... bash scripts/ons2_sw01.sh` command.

### 4.1 Option A: start.sh / Compose (recommended)

Use the unified startup script (wraps the compose commands and arm64 SSH startup):

```bash
# x86 local
bash scripts/start.sh x86

# arm64 robot local (no IP defaults to local)
bash scripts/start.sh arm64

# From the dev machine over SSH to the arm64 robot (default password 123456)
bash scripts/start.sh arm64 192.168.10.150
```

Equivalent compose commands:

```bash
# x86
docker compose -f docker/docker-compose.ros2.yml run --rm --name odin-nav odin-nav

# arm64 local
docker compose -f docker/docker-compose.ros2.arm64.yml run --rm --name odin-nav odin-nav
```

> `docker compose run` creates a one-off container and ignores compose `container_name`; both the script and the commands above pass `--name odin-nav`. With `--rm`, the container is removed after exit.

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
docker exec -it odin-nav bash -lc '
  source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash
  export ROS_DOMAIN_ID=0
  export RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
  python3 /opt/odin/ros2_ws/scripts/test_nav_control_ros2.py --allow-motion
'
```

See [01 · Quick Start §4](usage/01_quick_start.md#4-sending-missions--interactive-console) for services and examples.

### 4.6 Web console and Foxglove

The container uses `network_mode: host`, so container ports are directly reachable on the host:

- Web console (`:18090`): `python3 -m web_console.run --port 18090 --profile sw01` inside the container, then open
  `http://<host-ip>:18090` (`--profile` can be `my_robot` or omitted for auto-detection; see [Web Console guide](web_console.md)).
- Foxglove (`:8765`) and rosbridge (`:9090`) are started by `ons2_sw01.sh`; connect to
  `ws://<host-ip>:8765` / `ws://<host-ip>:9090`.

### 4.7 Environment inside `docker exec`

New shells created by `docker exec` do **not** inherit the entrypoint's `source`; run:

```bash
source /opt/ros/jazzy/setup.bash
source /opt/odin/ros2_ws/install/setup.bash
export ROS_DOMAIN_ID=0
export RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
```

## 5. From Source to Robot (arm64 Deployment)

`scripts/deploy_arm64.sh` only **syncs**; it does not compile. Keep build and deployment separate.

### 5.1 First-Time Setup (Robot Has No Source and No Image)

1. Prepare submodule, maps, SSH connectivity and qemu binfmt locally (see [§1](#1-prerequisites)).

2. Copy the complete project source and `docker/` config to the robot once (later deploys also sync `scripts/`, `ros2_ws/scripts/` and `docker/` config, but an initial full copy is still recommended):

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

3. Cross-compile arm64 artifacts locally:

   ```bash
   bash scripts/build_arm64.sh
   ```

   Output goes to `ros2_ws/install_arm64/`.

4. Transfer the arm64 environment image to the robot once (or after a dependency change):

   ```bash
   docker save odin-nav:jazzy-arm64 | gzip -1 | \
     ssh ssr@192.168.10.150 'gunzip | docker load'
   ```

   Alternatively build it natively on the robot after the source/docker config is present:

   ```bash
   ssh ssr@192.168.10.150
   cd /home/ssr/odin-test/Odin-Nav-Stack2
   docker compose -f docker/docker-compose.ros2.arm64.yml build
   ```

   The local x86 image `odin-nav:jazzy` cannot run on Orin; the robot needs `odin-nav:jazzy-arm64`.

5. Sync build artifacts, maps, configs and runtime scripts:

   ```bash
   bash scripts/deploy_arm64.sh 192.168.10.150
   ```

   `deploy_arm64.sh` behavior:
   - Default SSH password is `123456`; on authentication failure it prompts for a password. Override with a second argument or `ROBOT_PASSWORD`:
     ```bash
     bash scripts/deploy_arm64.sh 192.168.10.150 <password>
     ROBOT_PASSWORD=<password> bash scripts/deploy_arm64.sh 192.168.10.150
     ```
   - Default user `ssr`; remote project directory `/home/ssr/odin-test/Odin-Nav-Stack2` (override with `REMOTE_USER` / `REMOTE_ROOT`).
   - Automatically creates remote runtime directories: `customer_file`, `docker/logs/ros2`, `docker/maps/pcd`, `ros2_ws/install`, `ros2_ws/src`, etc.
   - Replaces remote `ros2_ws/install/` with `install_arm64/` using `--delete`, removing old x86 artifacts.
   - Syncs `ros2_ws/src` (maps, launch, `control_command.yaml`), `customer_file`, `scripts`, `ros2_ws/scripts`, `docker/` config, `robots`, `NeuPAN`, `web_console`, `sru`, `perception`; non-install dirs are merged (same-path files overwritten, remote-only files kept). `docker/logs/` and `docker/maps/` are excluded to preserve robot logs and PCD data.
   - Does not sync the environment image.

6. Start the robot container:

   From the local dev machine over SSH (default password `123456`):

   ```bash
   bash scripts/start.sh arm64 192.168.10.150
   ```

   Or log in to the robot and start locally:

   ```bash
   ssh ssr@192.168.10.150
   cd /home/ssr/odin-test/Odin-Nav-Stack2
   bash scripts/start.sh arm64
   ```

   Equivalent compose command:

   ```bash
   docker compose -f docker/docker-compose.ros2.arm64.yml \
     run --rm --name odin-nav odin-nav
   ```

   Inside the container:

   ```bash
   # my_robot profile
   bash scripts/ons2_my_robot.sh --map=<map-name>

   # sw01 profile
   bash scripts/ons2_sw01.sh --map=<map-name>
   ```

   Attach to console:

   ```bash
   tmux attach -t ons2_my_robot \; select-window -t control
   ```

### 5.2 Daily Updates (Multiple Robots)

```bash
# 1. Compile once after source changes
bash scripts/build_arm64.sh

# 2. Sync to multiple robots without recompiling
bash scripts/deploy_arm64.sh 192.168.10.150
bash scripts/deploy_arm64.sh 192.168.10.151

# 3. Start the target robot container (default password 123456)
bash scripts/start.sh arm64 192.168.10.150
```

- Map/config-only changes: skip `build_arm64.sh` and run `deploy_arm64.sh` directly.
- Changed `docker/` config: sync it separately, e.g.:
  ```bash
  rsync -az docker/ ssr@192.168.10.150:/home/ssr/odin-test/Odin-Nav-Stack2/docker/
  ```
- Changed `Dockerfile` or dependencies: rebuild `odin-nav:jazzy-arm64` and transfer it again.

## 6. Maintenance and Rebuild

```bash
docker images | grep odin-nav
docker ps -a

# Incremental x86 build
bash scripts/build_x86.sh

# Incremental arm64 cross-build
bash scripts/build_arm64.sh

# Force clean rebuild when needed
rm -rf ros2_ws/build ros2_ws/install ros2_ws/log
bash scripts/build_x86.sh

rm -rf ros2_ws/build_arm64 ros2_ws/install_arm64 ros2_ws/log_arm64
bash scripts/build_arm64.sh
```

- Map/config-only changes: no recompile and no image rebuild; restart `ons2_*.sh`.
- ROS 2 source/script/robot config changes: run the corresponding build script and restart the container; no environment image rebuild.
- Rebuild the environment image only when `Dockerfile`, system packages or Python dependencies change:
  ```bash
  docker rmi odin-nav:jazzy
  bash scripts/build_x86.sh

  docker rmi odin-nav:jazzy-arm64
  bash scripts/build_arm64.sh
  docker save odin-nav:jazzy-arm64 | gzip -1 | ssh ssr@192.168.10.150 'gunzip | docker load'
  ```
- Both build scripts reuse incrementally cached directories and automatically `chown` historical root-owned files. The first arm64 qemu build is slow; subsequent builds reuse the cache.

## 7. Troubleshooting

| Symptom | Cause / Fix |
|---|---|
| pip backtracks/compiles `scikit-learn` while building the env image | Missing `numpy<2` / `cvxpy<1.8` constraints; keep `/tmp/constraints.txt` in the Dockerfile |
| `download.pytorch.org` / `packages.ros.org` timeouts | Use `USE_CN_MIRROR=true` (daocloud base, Tsinghua apt/pip, SJTU CPU torch) |
| `ModuleNotFoundError: No module named 'tkinter'` | `python3-tk` is installed in the env image; keep it if changing the base image |
| `ros2 pkg list` does not show project packages in the env image | The env image has no `ros2_ws/install`; mount compiled artifacts via compose or run `build_x86.sh` / `build_arm64.sh` first |
| `PermissionError` or `Could not find a primary shell extension` during x86 build | Historical root-owned files in `ros2_ws/build`/`install`; both build scripts auto-detect and `chown` them |
| arm64 build waits a long time before `Starting >>>` | qemu emulation of bash/colcon is slow; the script bypasses the entrypoint to avoid loading `install` twice. Check qemu CPU activity; first package discovery can take tens of seconds |
| arm64 build fails with `./sru` missing | `ros2_ws/src/sru_nav/sru` is a symlink to repo-root `sru/src`; the cross-build mounts `sru:/opt/odin/sru:ro` |
| `docker compose run` container has a random suffix | `run` is a one-off container and ignores `container_name`; use `--name odin-nav` and remove old `docker-odin-nav-run-*` containers |
| Stack disappears after exiting container | Stack runs in tmux inside the container; run `bash scripts/ons2_*_stop.sh` before `exit` |
| `ros2: command not found` in `docker exec` | New shells are not pre-sourced; run `source /opt/ros/jazzy/setup.bash && source /opt/odin/ros2_ws/install/setup.bash` |
| Missing `empty.yaml` / `empty.pgm` or maps in container | Ensure host `ros2_ws/src/map_planner/maps` exists and is mounted via `ros2_ws/src`; keep bundled `empty.*` |
| `[FAIL] odin driver process not found` | Check `tmux capture-pane -p -t ons2_<profile>:odin \| tail`; verify `rviz2`, `lsusb` VID `2207` PID `0019`, or use `--mock-odin` |
| `[ERROR] [rviz2-5]: process has died ... exit code -6` | No X display; rviz2 exits harmlessly |
| `WARN: map file not found: .../map_opt.yaml` | Default map is `map_opt`; use `--map=empty` / `ons2_*_mapless.sh` or pass `--map=<name>` |
| Wrong relocalization path after changing `--map` | `ons2_*.sh` rewrites mounted `ros2_ws/src/.../control_command.yaml`; restart the script; edits persist in host source |
| Odin1 not visible in container | Keep `privileged: true`; host `lsusb` must show `2207:0019`. Current compose bind-mounts `/dev/bus/usb:/dev/bus/usb` for runtime hotplug; restart old containers to load the new config |
| Odin not detected after boot, replugging inside container does not help | Container may start before USB enumeration; old `devices:` only created nodes at container start. Use the current `/dev/bus/usb` directory bind mount and restart the container; verify host `lsusb | grep 2207` before starting |
| Want GPU | Install NVIDIA Container Toolkit; uncomment `runtime: nvidia` and rebuild env image with CUDA/GPU torch (arm64 details in §8) |
| After host reboot | `docker compose run --rm` containers do not auto-start; use `docker compose up -d`/systemd or native deployment |
| Missing mount dirs / root-owned dirs | `deploy_arm64.sh` auto-creates remote runtime dirs; for local x86 compose run `mkdir -p customer_file docker/logs/ros2 docker/maps/pcd` |
| `/scan` stalls, health shows `[FAIL] scan STALE` or `[SAFETY GATE ACTIVE]`, while the Odin driver is still publishing clouds | CycloneDDS fragments large clouds (~500 KB/frame at 10 Hz) over UDP; the default `net.core.rmem_max=212992` is too small and drops fragments. The container entrypoint and `ons2_source_ros2` raise `net.core.rmem_max` and `net.core.wmem_max` to 16 MiB when permitted (requires `privileged: true` + host network; override with `ROS_UDP_BUF_BYTES`). If not permitted, persist `/etc/sysctl.d/99-ros-udp.conf` on the host with `net.core.rmem_max=16777216` and `net.core.wmem_max=16777216`, then restart the stack |
| `exec format error` or missing image on robot | Robot must use `odin-nav:jazzy-arm64`; transfer with `docker save ... \| ssh ... 'gunzip \| docker load'` or build on robot |
| `deploy_arm64.sh` SSH authentication fails | Default password is `123456`; script prompts on failure; override with `ROBOT_PASSWORD` or second argument. Avoid leaving passwords in shell history |
| No `qemu-aarch64` | Run `docker run --privileged --rm docker.m.daocloud.io/tonistiigi/binfmt --install arm64` |
| `docker compose config` errors | Check compose mount paths and directories; the arm64 deploy script creates remote runtime dirs automatically |

## 8. Jetson Orin (arm64)

Orin (Ubuntu 22.04 / arm64) runs Ubuntu 24.04 + ROS 2 Jazzy inside the arm64 environment image:

| File/Script | Purpose |
|---|---|
| `docker/Dockerfile.jazzy.arm64` | arm64 environment-only image `odin-nav:jazzy-arm64`; validates target platform is arm64 |
| `docker/docker-compose.ros2.arm64.yml` | arm64 compose; mounts source, `ros2_ws/install`, maps and logs |
| `scripts/build_arm64.sh` | Cross-compiles locally to `ros2_ws/install_arm64`; auto-builds env image when missing/invalid |
| `scripts/deploy_arm64.sh` | Password SSH sync of arm64 artifacts/runtime files to the robot |

### 8.1 Environment Image

During local x86 cross-compilation (automatically checked/built by the script):

```bash
bash scripts/build_arm64.sh
```

Or build natively on Orin once/after dependency changes:

```bash
cd /home/ssr/odin-test/Odin-Nav-Stack2
docker compose -f docker/docker-compose.ros2.arm64.yml build
```

Defaults: `BASE_IMAGE=docker.m.daocloud.io/library/ros:jazzy-ros-base`, `USE_CN_MIRROR=true`.
For global networks:

```bash
USE_CN_MIRROR=false BASE_IMAGE=ros:jazzy-ros-base \
  docker compose -f docker/docker-compose.ros2.arm64.yml build
```

PyTorch defaults to CPU aarch64 wheels (`--only-binary=torch`, never compiled from source on the board): SJTU CPU index when `USE_CN_MIRROR=true`, otherwise `download.pytorch.org/whl/cpu`. For Jetson GPU torch matching your JetPack / container Python 3.12:

```bash
TORCH_INDEX_URL=https://pypi.jetson-ai-lab.io/jp6/cu126 \
TORCH_PACKAGE=torch==2.5.0 \
  docker compose -f docker/docker-compose.ros2.arm64.yml build
```

> Verify the wheel index/version for your JetPack; without a matching GPU wheel, default CPU torch still works (NeuPAN inference is slower).

### 8.2 Cross-Compile and Deploy

```bash
# Local x86: compile once
bash scripts/build_arm64.sh

# First time / after image changes: transfer env image to Orin
docker save odin-nav:jazzy-arm64 | gzip -1 | \
  ssh ssr@192.168.10.150 'gunzip | docker load'

# Sync artifacts, maps, configs (default password 123456)
bash scripts/deploy_arm64.sh 192.168.10.150
```

For a robot with no source at all, follow [§5.1](#51-first-time-setup-robot-has-no-source-and-no-image) to sync source + `docker/` once.
`deploy_arm64.sh` does not transfer the env image; it replaces remote `ros2_ws/install` with the arm64 artifacts and syncs `scripts/`, `ros2_ws/scripts/` and `docker/` config (excluding `docker/logs/` and `docker/maps/`).

### 8.3 Run

```bash
# From the dev machine over SSH (default password 123456)
bash scripts/start.sh arm64 192.168.10.150

# Or log in to the robot and start locally
ssh ssr@192.168.10.150
cd /home/ssr/odin-test/Odin-Nav-Stack2
bash scripts/start.sh arm64
```

Equivalent compose command:

```bash
docker compose -f docker/docker-compose.ros2.arm64.yml \
  run --rm --name odin-nav odin-nav
```

Inside the container:

```bash
bash scripts/ons2_my_robot.sh --map=<map-name>
# or sw01 profile: bash scripts/ons2_sw01.sh --map=<map-name>
tmux attach -t ons2_my_robot \; select-window -t control
```

- There is no X display, so `rviz2` exits with `exit code -6`; this **does not affect navigation**. Use Foxglove (`ws://<Orin IP>:8765`) or Web console (`http://<Orin IP>:18090`).
- Odin1 needs `privileged: true` + `/dev/bus/usb`; for a no-hardware smoke test use `bash scripts/ons2_my_robot.sh --map=empty --mock-odin --skip-reloc`.
- Optional GPU: requires NVIDIA Container Runtime on the Jetson host; uncomment `runtime: nvidia` in `docker-compose.ros2.arm64.yml` and rebuild with a GPU torch wheel.
