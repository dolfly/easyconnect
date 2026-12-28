# Dockerfile 多阶段重构 + noVNC → Selkies 设计

- 日期：2026-12-21
- 分支：`atrust-1.1.13.13`
- 状态：已评审，待实现

## 1. 背景

当前构建链路的问题：

1. **伪多阶段**：`Dockerfile` / `Dockerfile.vncless` / `Dockerfile.cli` 通过 `ARG BUILD_IMAGE` + `COPY --from=build` 引用一个**外部预先构建并推送**的 `easyconnect:build` 镜像，CI 里还要额外 `docker image rm` 清理中间镜像。
2. **重复**：三个运行时 Dockerfile 的 apt 安装块大量重复；`GOOGLE_CHROME` 的处理在两处逐字重复。
3. **无缓存复用**：没有 `.dockerignore`（`.git` 整个进构建上下文）；没有 BuildKit cache mount；CI 每次冷缓存全量重建 4 架构 × 4 产品 × 2 变体。
4. **CI 脚本膨胀**：`action.yml` 227 行里约 150 行是 shell，含 `docker manifest create/amend/push` 与按 version id 删 per-arch tag 的整套逻辑。
5. **参数传递脆弱**：`build-args/*.txt` 是 `--build-arg K=V` 的 shell 词串，靠 `$(cat)` 词分割；存在重复文件（`atrust-amd64.txt` 与 `atrust-2.5.16.20-amd64.txt`）与拼写错误（`atrust-mips64le_.txt`）。
6. **noVNC 性能不足**：浏览器端是 TCP 转发的 VNC 流，延迟高、帧率低。

## 2. 目标

- 单 Dockerfile 真多阶段，`--target` 选变体，stage 边界对齐缓存失效边界。
- 跨 run 缓存复用（registry cache），本地开发有 `.dockerignore` + cache mount。
- 用 Selkies（HTML5 流，默认单 TCP WebSocket）替换 noVNC。
- 目录结构自解释：`build-args/<product>/<version>.env`（架构差异收进键名）、`rootfs/{install,runtime}`、`scripts/`。
- CI 发布逻辑塌缩为「一次多平台构建直推 manifest list」。

## 3. 已确认决策

| # | 决策 | 结论 |
|---|---|---|
| 1 | 旧 `-f Dockerfile.vncless` 兼容性 | 可以改，同步更新文档 |
| 2 | 构建入口 | 单 Dockerfile + Makefile |
| 3 | CI 跨 run 缓存 | Registry 缓存（ghcr） |
| 4 | 多架构发布 | 一次多平台构建直推 manifest list |
| 5 | 重构深度 | 深度重构（含 build-args / rootfs 重组） |
| 6 | i386/mips64le 的 VNC 镜像 | 彻底删 noVNC，这两个架构不再发 VNC 镜像 |
| 7 | Selkies 安装方式 | `.deb`（GitHub release） |
| 8 | 环境变量 | `USE_NOVNC` → `USE_SELKIES`（破坏性改名） |

## 4. Dockerfile 阶段图

```dockerfile
# syntax=docker/dockerfile:1.7
ARG DEBIAN_IMAGE=debian:bookworm-slim

FROM ${DEBIAN_IMAGE} AS build          # 原 Dockerfile.build：只编 fake-hwaddr / fake-getlogin
FROM ${DEBIAN_IMAGE} AS apt-base       # qemu + 三组共有包 + socks 用户
FROM apt-base        AS apt-gui        # + libx11-xcb1 libnss3 libasound2 fonts-wqy-microhei
                                       #   psmisc libssl-dev libxss1 libxtst6 xclip
FROM apt-gui         AS apt-vnc        # + tigervnc-standalone-server tigervnc-tools flwm x11-utils
FROM apt-gui         AS apt-vncless    # + libxaw7
FROM apt-base        AS apt-cli        # + busybox 的 ps/kill/killall 符号链接
FROM apt-vnc         AS apt-vnc-selkies# + selkies .deb（ARG SELKIES_VERSION）
FROM apt-vnc-selkies AS apt-vnc-ec     # + libgtk2.0-0 libdbus-glib-1-2 libgconf-2-4
                                       #   libnspr4:$EC_HOST libnss3:$EC_HOST
FROM apt-vnc-selkies AS apt-vnc-trust  # + libssl1.1 libatk-bridge2.0-0 libgtk-3-0 libgbm1
                                       #   libqt5x11extras5 procps libqt5core5a libqt5network5
                                       #   libqt5widgets5 libldap-2.4-2 stalonetray libproxy1v5

FROM apt-vnc-ec      AS ec-vnc         # ← 默认 target
FROM apt-vnc-trust   AS trust-vnc      # atrust / etrust 共用，靠 VPN_TYPE 区分
FROM apt-vncless     AS vncless
FROM apt-cli         AS cli
```

**4 个 target**：`ec-vnc`（默认）、`trust-vnc`、`vncless`、`cli`。vncless 不区分 ec/trust——现状 `Dockerfile.vncless` 根本没有 `extra_pkgs`，这是既有行为，本次不改。

**缓存边界原则**：易变的东西放最后。`VPN_URL` / `VPN_TYPE` / `VPN_DEB_PATH` 只在最后一个 stage 的 `install-vpn-gui.sh` 用到，换版本号只失效最后 2~3 层，`apt-*` 层全部命中。`GOOGLE_CHROME` / `CHROMIUM` 从主 apt RUN 拆成独立 RUN（现状同层，一改就全量重装）。

**Cache mount**：

- `/var/lib/apt/lists` + `/var/cache/apt/archives`（`sharing=locked`，配 `keep-cache` 的 apt.conf）
- `/tmp/dl`：selkies deb、VPN deb 的下载目录。实现里每次都重新下载（`install-vpn-gui.sh` 不做「已存在则跳过」），靠 cache mount 与 `sharing=locked` 保证正确性，重复下载只是多花一次网络往返

`BUILD_IMAGE` ARG 与 `COPY --from=build` 引用外部镜像的写法整体删除。

## 5. Selkies 集成

### 5.1 调研结论（一手来源：selkies-project/selkies README、`docs/native.md`、`docs/settings.md`、PyPI 元数据）

- 架构支持**仅 x86_64 / aarch64**（PyPI 2.3.1 只有 `manylinux_2_17_x86_64`、`manylinux_2_28_aarch64` 及 musl 变体）；i386、mips64le 无包。
- 默认传输是**单条 TCP 的 WebSocket**，WebRTC 需 `--mode=webrtc` 显式开启；默认模式不需要 STUN/TURN、不需要额外 UDP 端口。
- 默认端口 `8080`，与现 noVNC 入口一致。
- 不需要 GStreamer：单个 `selkies` 可执行文件自带 web client、pixelflux（编码）、pcmflux（音频）。
- `.deb` 只依赖 libc 与 libstdc++，装到 `/opt/selkies`，可执行文件在 `/usr/bin/selkies`。
- basic auth 密码解析顺序 `SELKIES_BASIC_AUTH_PASSWORD` → `PASSWORD` → `PASSWD`，与本项目现有 `-e PASSWORD=xxxx` 天然对齐。
- `SELKIES_ENABLE_HTTPS` 默认 `false`（纯 HTTP）；`SELKIES_PUBLIC` 默认 `false`（容器内需显式开启）；`SELKIES_ENABLE_RESIZE` 默认 `true`。
- 许可证 MPL 2.0。

### 5.2 安装 stage

```dockerfile
FROM apt-vnc        AS apt-vnc-selkies
ARG SELKIES_VERSION=2.3.1
RUN --mount=type=cache,target=/tmp/dl \
    . /tmp/build-scripts/config-apt.sh && apt-get update && \
    arch="$(dpkg --print-architecture)"; [ arm64 != "$arch" ] || arch=aarch64 && \
    wget -O /tmp/dl/selkies.deb \
      "https://github.com/selkies-project/selkies/releases/download/${SELKIES_VERSION}/selkies-${SELKIES_VERSION}-${arch}.deb" && \
    apt-get install -y --no-install-recommends /tmp/dl/selkies.deb && \
    rm -rf /var/lib/apt/lists/*
```

### 5.3 运行时接线

`rootfs/runtime/usr/local/bin/start.sh` 中替换原 `USE_NOVNC` 分支：

```sh
# 环境变量 USE_SELKIES 不为空时，在 8080 端口启动 selkies
if [ -n "$USE_SELKIES" ]; then
	open_port 8080
	# PASSWORD 为空时关掉 basic auth，保持与旧版 noVNC 一致的“无密码”行为
	if [ -n "$PASSWORD" ]; then
		selkies --public --port=8080 --enable-https=false &
	else
		selkies --public --port=8080 --enable-https=false --enable-basic-auth=false &
	fi
fi
```

`XDG_RUNTIME_DIR=/tmp` 兜底导出，避免音频路径报错。

### 5.4 删除清单

| 删除项 | 原因 |
|---|---|
| build stage 的 noVNC / websockify 下载段 + `NOVNC_METHOD` + `GOPROXY` | noVNC 不再存在 |
| `rootfs/runtime/etc/tinyproxy-novnc.conf` | 8080 反代不再需要 |
| `rootfs/runtime/usr/local/bin/novnc-min-size.sh` | 启动脚本 |
| `rootfs/runtime/usr/local/bin/novnc-easy-novnc.sh` | 启动脚本 |
| `COPY --from=build .../novnc/` | 产物 |
| `USE_NOVNC` 环境变量 | 换成 `USE_SELKIES` |
| `Dockerfile.build` 文件本身 | 合并进 `Dockerfile` 的 `build` stage |

保留：`fake-getlogin`（`start-sangfor.sh` 仍在用）、`tinyproxy-bin`（8888 的 http 代理需要）、`tinyproxy-ws` 编译段与 `TINYPROXY_COMMIT`（`COPY --from=build /results/tinyproxy-ws/ /` 会覆盖 `/usr/bin/tinyproxy`，8888 的代理实际跑的是这个带 websocket 补丁的版本，删掉会静默换成发行版版本，故不在本次范围内动）。

## 6. 目录结构

```
.
├─ Dockerfile                  # 单文件多 stage；4 个 target
├─ Makefile                    # 构建入口
├─ .dockerignore               # 新增
├─ build-args/                 # <product>/<version>.env（键带架构后缀）
│  ├─ ec/{7.6.3,7.6.7}.env
│  ├─ atrust/{2.2.16,2.3.10.65,2.3.10_sp3,2.3.10_sp4,2.4.10.50,2.5.16.20}.env
│  └─ etrust/1.1.13.13_10782.env
├─ build-scripts/              # 不变
├─ rootfs/
│  ├─ install/                 # 原 docker-root-preinst（安装期 overlay）
│  └─ runtime/                 # 原 docker-root（运行期 overlay）
├─ scripts/
│  ├─ lib.sh                   # 镜像名/tag 推导、.env 加载、buildx 封装
│  ├─ build.sh                 # 单目标构建
│  ├─ build-all.sh             # 全矩阵构建 + 推送
│  └─ ci-build-push.sh         # CI 入口
├─ examples/{docker-compose.yml,macos_example.sh}
├─ ci/pkg_version.xml          # 从根目录挪入
└─ doc/                        # 全部同步
```

### 6.1 build-args 格式

每个产品-版本一个文件，纯 `KEY=VALUE` 可 `source`；**架构相关的键带架构后缀**，由 `install-vpn-gui.sh` 在构建时按 `dpkg --print-architecture` 选：

```bash
# build-args/ec/7.6.7.env
VPN_TYPE="EC_GUI"
VPN_URL_AMD64="https://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_767/EasyConnect_x64_7_6_7_3.deb"
VPN_URL_I386="https://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_767/EasyConnect_x86_7_6_7_3.deb"
VPN_URL_ARM64="https://download.sangfor.com.cn/.../SSLVPN%E4%BF%A1%E5%88%9B%E5%AE%A2%E6%88%B7%E7%AB%AF/....zip"
VPN_DEB_PATH_ARM64="02-升级包及安装文件/EasyConnect_UOS_arm64-20220302.deb"
VPN_URL_MIPS64LE="https://download.sangfor.com.cn/.../....zip"
VPN_DEB_PATH_MIPS64LE="02-升级包及安装文件/EasyConnect_mips64.deb"

# build-args/etrust/1.1.13.13_10782.env
VPN_TYPE="ETRUST"
GOOGLE_CHROME="1"
VPN_URL_AMD64="http://bj.bcebos.com/safe-sig/opinit/etrust_1.1.13.13_10782_amd64.deb"
```

`scripts/lib.sh` 用 `set -a; . <file>; set +a` 加载，把文件里所有键原样转成 `--build-arg`。unversioned 别名（`atrust-amd64` 等）删除，改用 Makefile 的 `ATRUST_VERSION` / `ETRUST_VERSION` 默认值；`other.env`（`EC_HOST=amd64`）取消，需要时用 `--build-arg EC_HOST=amd64` 手动指定。

**为什么用架构后缀**：`docker buildx build --platform a,b,c` 只接受一套 `--build-arg`，而各架构的 `VPN_URL` 不同。把架构差异收进 build-arg 的键名、在脚本里按 `TARGETARCH` 选，才能让「一次多平台构建直推 manifest list」成立。

### 6.2 install-vpn-gui.sh 的架构选择

`build-scripts/install-vpn-gui.sh` 改成按架构取 URL，并支持 `DL_DIR` 把 deb 下到 cache mount：

```sh
cd "${DL_DIR:-/tmp}" &&
. /tmp/build-scripts/get-echost-names.sh &&
ec_arch_key="$( printf %s "$(dpkg --print-architecture)" | tr '[:lower:]' '[:upper:]' )" &&
eval "VPN_URL_CUR=\${VPN_URL_${ec_arch_key}}" &&
eval "VPN_DEB_PATH_CUR=\${VPN_DEB_PATH_${ec_arch_key}}" &&
if [ -z "${VPN_URL_CUR}" ]; then
	echo "install-vpn-gui.sh: 没有架构 ${ec_arch_key} 的 VPN_URL" >&2 && exit 1
fi &&
if [ -z "${VPN_DEB_PATH_CUR}" ]; then
	wget "${VPN_URL_CUR}" -O VPN.deb
else
	wget "${VPN_URL_CUR}" -O VPN.zip &&
	busybox unzip -p VPN.zip "${VPN_DEB_PATH_CUR}" > VPN.deb &&
	rm VPN.zip
fi &&
```

（其余部分不变；`get-echost-names.sh` 改用绝对路径 `/tmp/build-scripts/...`，因为 `DL_DIR` 可能不是 `/tmp`。）

### 6.3 .dockerignore

```
.git
.github
doc
docs
examples
ci
build-args
scripts
Makefile
*.md
```

## 7. 构建入口

### 7.1 Makefile

```make
IMAGE ?= <your-name>/easyconnect
ARCH  ?= amd64
VERSION ?= 7.6.7
ATRUST_VERSION ?= 2.5.16.20
ETRUST_VERSION ?= 1.1.13.13_10782

make vnc     VERSION=7.6.7 ARCH=arm64 TAG=7.6.7-arm64   # → target ec-vnc
make vncless VERSION=7.6.3 ARCH=mips64le
make atrust  VERSION=2.5.16.20 ARCH=amd64
make cli
make build-all                                        # 全矩阵，多平台直推
```

`make vnc ARCH=i386` / `ARCH=mips64le` 直接报错退出（VNC 镜像不再支持这两个架构），`vncless` 与 `cli` 不受限。

### 7.2 scripts 职责

- `lib.sh`：`ec_image_name` / `atrust_image_name` / `etrust_image_name`（registry + owner 推导，ghcr 要求全小写）、`to_tag`（原 action.yml 的 `to-tag`）、`load_env`、`build_args`、`docker_buildx`（统一 cache 参数）。
- `build.sh`：单目标 `docker buildx build --target ... --platform linux/$ARCH --load`。
- `build-all.sh`：遍历产品 × 版本 × 变体，**每个组合一次** `docker buildx build --platform <该变体支持的架构>`（vnc 只取 amd64/arm64，vncless/cli 取各自支持的架构），`--push` + registry cache。
- `ci-build-push.sh`：登录后调 `build-all.sh`，保持 `master`/`develop`/分支前缀规则。

## 8. CI 与发布

`.github/actions/build-and-push-docker-image/action.yml` 瘦身为：

```yaml
steps:
  - uses: actions/checkout@v4
  - uses: docker/setup-buildx-action@v3
  - uses: docker/setup-qemu-action@v3
  - uses: docker/login-action@v3
  - run: ./scripts/ci-build-push.sh
```

每个 (产品, 版本, 变体) 一次构建：

```bash
docker buildx build --platform "$platforms" -t "$image:$tag" --push \
  --cache-from type=registry,ref=$image:buildcache \
  --cache-to   type=registry,ref=$image:buildcache,mode=max \
  --target "$target" $(build_args "$env_file") -f Dockerfile .
```

**删除**：`docker manifest create/amend/push`、`docker push --all-tags`、按 version id 的 `delete_tag`、`docker image rm` 中间镜像。多平台构建直推出来的就是 manifest list，不再产生 per-arch 中间 tag。

tag 方案不变：`7.6.7` / `vncless-7.6.7` / `latest` / `vncless` / `atrust[-vncless]` / `etrust[-vncless]` / `cli`。

`check-easyconnect-versions.yml` 同步：`actions/checkout@v2` → `v4`，`pkg_version.xml` 路径改为 `ci/pkg_version.xml`。

## 9. 文档变更

- `doc/build.md`：重写。4 个 target、`make` 用法、删掉 `Dockerfile.build` / `NOVNC_METHOD` / `TINYPROXY_COMMIT` 章节、新增 `SELKIES_VERSION`、注明 VNC 镜像仅 amd64/arm64。
- `doc/development.md`：更新结构树（rootfs、scripts、build-args 布局、Dockerfile target）。
- `doc/usage.md`：`USE_NOVNC` → `USE_SELKIES`，说明 8080 端口与 `PASSWORD` 复用。
- `README.md`：图形界面版支持的架构列表同步（去掉 i386/mips64le 的浏览器入口描述）。
- `examples/docker-compose.yml`：补 `USE_SELKIES` 示例。

## 10. 验证计划

1. `make vnc ARCH=amd64` → 构建成功；`docker run --rm <img> sh -c 'cat /etc/vpn-type; selkies --version; ls /usr/local/bin'`
2. 同一命令再跑一次 → `apt-*` 层 `CACHED`（证明缓存复用生效）
3. `make vncless ARCH=amd64`、`make cli ARCH=amd64`、`make atrust ARCH=amd64` 各构建一次
4. `make vnc ARCH=arm64`（qemu 交叉）→ 能构建，确认 aarch64 的 selkies deb 装得上
5. 新旧镜像 `dpkg -l` 对比，差异只应剩 `+selkies`、`-tinyproxy-ws` / `-novnc` 相关
6. 运行时：`USE_SELKIES=1` 起容器，浏览器开 `127.0.0.1:8080` 能看到 selkies 页面并出 X 画面
7. CI：`workflow_dispatch` 先只推 amd64 验证，再放开全架构

## 11. 风险与回滚

| 风险 | 应对 |
|---|---|
| selkies 在 qemu 下构建 arm64 极慢 | 先只跑 amd64；arm64 单独验证；必要时给 arm64 单独 workflow |
| tigervnc 的 RANDR 与 `--enable-resize`（默认开）不兼容 | 实测；不行则加 `--enable-resize=false` |
| VNC 镜像体积 +~150MB | 已知代价，文档说明 |
| 破坏性变更：`USE_NOVNC` 失效、i386/mips64le 无 VNC 镜像、8080 页面更换 | 文档标注；旧 tag 仍可拉取 |
| registry cache 在 ghcr 累积 | 每个 image 一个 `buildcache` tag，可手动删 |

回滚：保留旧 tag 不删；代码回滚只需 revert 本次提交（`build-args` 与 `rootfs` 的重命名是纯 `git mv`）。