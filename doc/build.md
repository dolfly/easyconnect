# 构建说明

镜像由单个 `Dockerfile` 的多阶段构建产出，用 `--target` 选择版本类型：

| target | 说明 |
|--------|------|
| `ec-vnc` | EasyConnect 带 VNC 的图形界面版 |
| `trust-vnc` | aTrust / eTrust 带 VNC 的图形界面版 |
| `vncless` | 不带 VNC 的图形界面版（依赖 X11 socket），EC 与 aTrust/eTrust 共用 |
| `cli` | 纯命令行版，只有 amd64 的包，`build-all` 也只发 amd64 |

`--target` 必须显式给出：它是 `Dockerfile` 的最后一个阶段，省略 `--target` 只会构建出 `cli`。

图形界面版一个镜像仅可包含一个 EasyConnect 版本，纯命令行版可包含多个 EasyConnect 版本。

## 镜像名与 tag

镜像名是 `ghcr.io/<owner>/easyconnect`、`ghcr.io/<owner>/atrust`、`ghcr.io/<owner>/etrust`（`<owner>` 取 `GITHUB_REPOSITORY_OWNER`，本地取用户名，均转小写）。

tag 由当前分支加版本号拼出，用 `-` 连接：`master` 分支没有前缀，`develop` 用 `dev`，其他分支用分支名，CI 里是 detached HEAD 时用短 commit id，但 release（tag）构建没有前缀，而是额外打一组带 release 版本号的固定 tag。EasyConnect 的浮动 tag 带版本号（`7.6.7`、`vncless-7.6.7`），aTrust / eTrust 的浮动 tag 不带（`latest`、`vncless`），`cli` 是 `cli`，`7.6.7` 同时是 `latest`。`TAG` 可整体覆盖。

release 构建（`GITHUB_REF_TYPE=tag`，tag 名如 `v0.0.1`）会**同时**推送浮动 tag 与固定 tag，固定 tag 命名是 `<软件版本>-<release tag>`（aTrust / eTrust 也补上软件版本）：

| 镜像 | 浮动 tag | 固定 tag（`v0.0.1` 为例） |
|------|----------|---------------------------|
| easyconnect（ec-vnc 7.6.7） | `latest`、`7.6.7` | `7.6.7-v0.0.1` |
| easyconnect（vncless 7.6.7） | `vncless`、`vncless-7.6.7` | `vncless-7.6.7-v0.0.1` |
| easyconnect（ec-vnc 7.6.3） | `7.6.3` | `7.6.3-v0.0.1` |
| easyconnect（vncless 7.6.3） | `vncless-7.6.3` | `vncless-7.6.3-v0.0.1` |
| easyconnect（cli） | `cli` | `cli-v0.0.1` |
| atrust（trust-vnc） | `latest` | `2.5.16.20-v0.0.1` |
| atrust（vncless） | `vncless` | `vncless-2.5.16.20-v0.0.1` |
| etrust（trust-vnc） | `latest` | `1.1.13.13_10782-v0.0.1` |
| etrust（vncless） | `vncless` | `vncless-1.1.13.13_10782-v0.0.1` |

这样后续再发新 release 只更新浮动 tag，不会覆盖旧 release 的固定 tag。

## CI 触发方式

`.github/workflows/build-and-push-docker-image.yml` 有两个触发器：

- 手动（`workflow_dispatch`）：在 Actions 页面选分支运行，或 `gh workflow run build-and-push-docker-image.yml -R <owner>/easyconnect --ref <branch>`。镜像 tag 带分支前缀，适合出测试镜像。
- 发布（`release` 的 `published`）：在仓库里发布 release 时自动构建并推送到 GHCR，tag 不带分支前缀，产出的是正式镜像。草稿、编辑已有 release 都不会触发。

两种方式跑的都是 `scripts/ci-build-push.sh`，即 `build-all.sh` 全矩阵。

## 用 make 构建（推荐）

```bash
make vnc VERSION=7.6.7                        # easyconnect:7.6.7
make vncless VERSION=7.6.3 ARCH=arm64        # easyconnect:vncless-7.6.3
make atrust                                   # atrust（版本取 ATRUST_VERSION，tag 不带版本号）
make atrust-vncless                           # atrust:vncless
make etrust ETRUST_VERSION=1.1.13.13_10782    # etrust
make etrust-vncless                           # etrust:vncless
make cli
make build-all                                # 全矩阵，多平台直推（已默认 PUSH=1）
make check                                    # 只做 Dockerfile 静态检查
```

`ARCH` 默认为 `amd64`，可写 `arm64`、`i386`；`PUSH=1` 改为推送而非本地 `--load`（`build-all` 因为要出多平台 manifest list，必须为 1，已默认打开）。`make vnc ARCH=i386` 会直接报错退出（VNC 镜像不再支持 i386），`make cli ARCH=arm64` 同理（只有 amd64 的包）；`vncless` 支持 amd64/arm64/i386。**mips64le 已不支持**：官方 debian 镜像（bookworm/bullseye/trixie）都没有这个架构，构建时会在拉 base 阶段失败，所以 `ARCH=mips64le` 会被提前拒绝，`build-all` 的矩阵里也已去掉。

## 构建参数

参数按 `产品/版本` 放在 [`build-args/`](../build-args/) 下，一个 `.env` 文件对应一个镜像。URL 类参数按架构加后缀（`VPN_URL_AMD64`、`VPN_URL_ARM64`、`VPN_URL_I386`、`VPN_URL_MIPS64LE`），构建时按 `EC_HOST`（为空则取 BuildKit 的 `TARGETARCH`）挑选，因此一次多平台构建只需一个 `.env`。

- `VPN_TYPE`: `EC_GUI`（默认）、`ATRUST`、`ETRUST`
- `VPN_URL_<ARCH>`（仅图形界面版）: deb 包下载地址（`VPN_DEB_PATH_<ARCH>` 非空时则是 zip 包地址）
- `VPN_DEB_PATH_<ARCH>`（仅图形界面版）: zip 包中 deb 包的路径，见 <https://github.com/Hagb/docker-easyconnect/issues/25#issuecomment-1233369467>
- `GOOGLE_CHROME`: 默认为空，不为空时安装 Google Chrome，用于 web 认证
- `CHROMIUM`: 默认为空，不为空时安装 chromium，用于 web 认证
- `ELECTRON_URL` / `USE_VPN_ELECTRON`（仅图形界面版）: 在非 amd64 架构上把 EasyConnect 前端自带的 electron 换成可原生执行的 electron。各架构已在 `install-vpn-gui.sh` 中预设，`ELECTRON_URL` 仅用于覆盖；EasyConnect 自带的 electron 是 v1.6.7，为兼容性应只用 v1.x.xx；暂不适用于 aTrust。`USE_VPN_ELECTRON` 是反向开关：在原生架构上它不为空时保留 EasyConnect 自带的 electron，不替换
- `SELKIES_VERSION`: selkies 版本，默认 `2.3.1`

以下参数不在 `.env` 里，按需 `--build-arg` 传入：

- `EC_HOST`: 目标架构（EasyConnect deb 与交叉编译工具链都按它选），默认为空表示与 `TARGETARCH` 一致
- `MIRROR_URL` / `SECURITY_MIRROR_URL`: Debian 镜像站
- `ANDROID_PATCH`: 不为空时给 apt 加 Android 的 patch 源（`config-apt.sh`）
- `http_proxy` / `https_proxy`: 代理；代理 ip 为本机 `127.0.0.1` 时需加 `--network host`
- `TINYPROXY_COMMIT`: 构建支持 websocket 的 [tinyproxy](https://github.com/tinyproxy/tinyproxy) 的 commit
- `EC_CLI_URL` / `EC_763_URL` / `EC_767_URL`（仅 `cli` target）

## 直接用 docker buildx

```bash
docker buildx build --target ec-vnc --platform linux/amd64 \
  --build-arg VPN_TYPE=EC_GUI \
  --build-arg VPN_URL_AMD64=https://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_767/EasyConnect_x64_7_6_7_3.deb \
  -t <your-name>/easyconnect:7.6.7 --load .
```

## 构建带有 chromium 的 VNC 镜像

web 认证需要浏览器时，构建时加 `--build-arg CHROMIUM=1`（或 `--build-arg GOOGLE_CHROME=1`，官方源只有 amd64 包），运行时再加 `-e CHROMIUM=1` 让容器启动 chromium：

```bash
make vnc VERSION=7.6.7 CHROMIUM=1
```

`CHROMIUM` 是构建参数与运行时环境变量同名的两个开关：构建时决定镜像里装不装 chromium，运行时决定 `start.sh` 要不要拉起它。

## 构建缓存

`/var/cache/apt` 与 `/tmp/dl` 是 BuildKit cache mount，重复构建时 apt 包与下载文件都会复用，无需先构建中间镜像。CI 额外使用 registry cache，缓存放的是**代码仓库**（`github.repository`）而不是镜像仓库：

```bash
CACHE_REF=ghcr.io/<owner>/docker-easyconnect:buildcache make vnc VERSION=7.6.7
```

等价的 buildx 写法：

```bash
docker buildx build \
  --cache-from type=registry,ref=ghcr.io/<owner>/docker-easyconnect:buildcache \
  --cache-to   type=registry,ref=ghcr.io/<owner>/docker-easyconnect:buildcache,mode=max \
  ...
```
