# 构建说明

镜像由单个 `Dockerfile` 的多阶段构建产出，用 `--target` 选择版本类型：

| target | 说明 |
|--------|------|
| `ec-vnc` | EasyConnect 带 VNC 的图形界面版（默认 target） |
| `trust-vnc` | aTrust / eTrust 带 VNC 的图形界面版 |
| `vncless` | 不带 VNC 的图形界面版（依赖 X11 socket），EC 与 aTrust/eTrust 共用 |
| `cli` | 纯命令行版，仅 amd64 |

图形界面版一个镜像仅可包含一个 EasyConnect 版本，纯命令行版可包含多个 EasyConnect 版本。

## 用 make 构建（推荐）

```bash
make vnc VERSION=7.6.7                        # easyconnect:7.6.7
make vncless VERSION=7.6.3 ARCH=mips64le
make atrust                                   # atrust（版本取 ATRUST_VERSION，tag 不带版本号）
make atrust-vncless                           # atrust-vncless
make etrust ETRUST_VERSION=1.1.13.13_10782    # etrust
make etrust-vncless                           # etrust-vncless
make cli
make build-all                                # 全矩阵，多平台直推
make check                                    # 只做 Dockerfile 静态检查
```

`ARCH` 默认为 `amd64`，可写 `arm64`、`i386`、`mips64le`；`TAG` 可覆盖自动推导的 tag；`PUSH=1` 改为推送而非本地 `--load`。`make vnc ARCH=i386` 与 `ARCH=mips64le` 会直接报错退出（VNC 镜像不再支持这两个架构），`vncless` 与 `cli` 不受限。

## 构建参数

参数按 `产品/版本` 放在 [`build-args/`](../build-args/) 下，一个 `.env` 文件对应一个镜像。URL 类参数按架构加后缀（`VPN_URL_AMD64`、`VPN_URL_ARM64`、`VPN_URL_I386`、`VPN_URL_MIPS64LE`），构建时由 `TARGETARCH` 自动挑选，因此一次多平台构建只需一个 `.env`。

- `VPN_TYPE`: `EC_GUI`（默认）、`ATRUST`、`ETRUST`
- `VPN_URL_<ARCH>`（仅图形界面版）: deb 包下载地址（`VPN_DEB_PATH_<ARCH>` 非空时则是 zip 包地址）
- `VPN_DEB_PATH_<ARCH>`（仅图形界面版）: zip 包中 deb 包的路径，见 <https://github.com/Hagb/docker-easyconnect/issues/25#issuecomment-1233369467>
- `GOOGLE_CHROME`: 默认为空，不为空时安装 Google Chrome，用于 web 认证
- `CHROMIUM`: 默认为空，不为空时安装 chromium，用于 web 认证
- `ELECTRON_URL` / `USE_VPN_ELECTRON`（仅图形界面版）: 在非 amd64 架构上把 EasyConnect 前端自带的 electron 换成可原生执行的 electron。各架构已在 `install-vpn-gui.sh` 中预设，`ELECTRON_URL` 仅用于覆盖；EasyConnect 自带的 electron 是 v1.6.7，为兼容性应只用 v1.x.xx；暂不适用于 aTrust
- `SELKIES_VERSION`: selkies 版本，默认 `2.3.1`

以下参数不在 `.env` 里，按需 `--build-arg` 传入：

- `EC_HOST`: EasyConnect deb 包的架构，默认为空表示与容器运行架构一致
- `MIRROR_URL` / `SECURITY_MIRROR_URL`: Debian 镜像站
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

`/var/cache/apt` 与 `/tmp/dl` 是 BuildKit cache mount，重复构建时 apt 包与下载文件都会复用，无需先构建中间镜像。CI 额外使用 registry cache：

```bash
docker buildx build \
  --cache-from type=registry,ref=ghcr.io/<owner>/<repo>:buildcache \
  --cache-to   type=registry,ref=ghcr.io/<owner>/<repo>:buildcache,mode=max \
  ... 
```
