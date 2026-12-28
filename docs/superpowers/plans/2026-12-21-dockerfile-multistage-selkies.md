# Dockerfile 多阶段重构 + Selkies 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把四个 Dockerfile 合并成单文件多阶段构建，用 Selkies 替换 noVNC，并让 CI 通过 registry cache 复用缓存、一次多平台构建直推 manifest list。

**Architecture:** 单个 `Dockerfile` 内分 `build`（编译 .so）、`apt-base`/`apt-gui`/`apt-vnc`/`apt-vncless`/`apt-cli`（apt 依赖，按缓存失效边界分层）、`apt-vnc-selkies`，以及四个终态 target `ec-vnc`（默认）/`trust-vnc`/`vncless`/`cli`。架构差异收进 build-arg 键名（`VPN_URL_AMD64` 等），由 `install-vpn-gui.sh` 按 `dpkg --print-architecture` 选择，从而支持 `--platform` 多架构单次构建。

**Tech Stack:** Docker BuildKit（`# syntax=docker/dockerfile:1.7`、cache mount）、bash、GNU Make、GitHub Actions、Selkies 2.3.1（.deb）。

---

## 文件结构

| 文件 | 职责 |
|---|---|
| `Dockerfile` | 唯一构建文件，4 个 target：`ec-vnc`（默认）/`trust-vnc`/`vncless`/`cli` |
| `.dockerignore` | 排除 `.git`/`doc`/`scripts`/`build-args` 等，缩小构建上下文 |
| `Makefile` | 本地构建入口，透传 `ARCH/TAG/VERSION/PUSH/CACHE_REF` |
| `scripts/lib.sh` | `to_tag`、`branch_prefix`、`image_name`（及 `ec_image_name`/`atrust_image_name`/`etrust_image_name`）、`build_args`、`load_build_args`、`docker_buildx` |
| `scripts/build.sh` | 单目标构建（`--load` 或 `--push`） |
| `scripts/build-all.sh` | 全矩阵多平台构建（`PUSH=1` 直推） |
| `scripts/ci-build-push.sh` | CI 入口：置 `PUSH=1` 后调 `build-all.sh` |
| `build-args/<product>/<version>.env` | 版本参数，架构差异用键后缀表达 |
| `rootfs/install/` | 安装期 overlay（原 `docker-root-preinst`） |
| `rootfs/runtime/` | 运行期 overlay（原 `docker-root`） |
| `examples/macos.sh` | macOS 使用示例（原 `macos_example.sh`） |
| `ci/pkg_version.xml` | 版本检查基线（原在根目录） |

**删除**：`Dockerfile.build`、`Dockerfile.vncless`、`Dockerfile.cli`、`docker-root/`、`docker-root-preinst/`、`build-args/*.txt`、`rootfs/runtime/etc/tinyproxy-novnc.conf`、`rootfs/runtime/usr/local/bin/novnc-*.sh`、根目录 `macos_example.sh`、`pkg_version.xml`。

---

## Task 1: 构建上下文与公共函数

**Files:**
- Create: `.dockerignore`
- Create: `scripts/lib.sh`

- [ ] **Step 1: 写 `.dockerignore`**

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

- [ ] **Step 2: 写 `scripts/lib.sh`**

```bash
#!/usr/bin/env bash
# 构建公共函数：tag 推导、build-args 加载、buildx 封装

# to_tag [词...]：跳过空词，用 - 连接并转小写；全空时输出 latest
to_tag() {
	local tag= a
	for a in "$@"; do
		[ -n "$a" ] || continue
		tag="${tag:+$tag-}$a"
	done
	if [ -n "$tag" ]; then
		printf '%s' "$tag" | tr '[:upper:]' '[:lower:]' | tr '/' '-'
	else
		echo latest
	fi
}

# build_args <file.env>：source 后把白名单里的键打印成 KEY=VALUE 行
build_args() {
	local file="$1" k v
	[ -f "$file" ] || { echo "build_args: 找不到 $file" >&2; return 1; }
	(
		set -a
		# shellcheck disable=SC1090
		. "$file"
		set +a
		for k in VPN_TYPE EC_HOST ELECTRON_URL USE_VPN_ELECTRON GOOGLE_CHROME CHROMIUM \
		         MIRROR_URL SECURITY_MIRROR_URL ANDROID_PATCH SELKIES_VERSION \
		         VPN_URL_AMD64 VPN_URL_I386 VPN_URL_ARM64 VPN_URL_MIPS64LE \
		         VPN_DEB_PATH_AMD64 VPN_DEB_PATH_I386 VPN_DEB_PATH_ARM64 VPN_DEB_PATH_MIPS64LE; do
			v="${!k:-}"
			if [ -n "$v" ]; then
				printf '%s=%s\n' "$k" "$v"
			fi
		done
	)
}

# image_name <产品目录名>：<REGISTRY>/<owner>/<name>，ghcr 要求全小写
image_name() {
	local registry="${REGISTRY:-ghcr.io}" owner name
	owner="$( printf %s "${GITHUB_REPOSITORY_OWNER:-$(id -un)}" | tr '[:upper:]' '[:lower:]' )"
	name="$( printf %s "${1:-}" | tr '[:upper:]' '[:lower:]' )"
	printf '%s/%s/%s' "$registry" "$owner" "$name"
}

ec_image_name()     { image_name easyconnect; }
atrust_image_name() { image_name atrust; }
etrust_image_name() { image_name etrust; }

# load_build_args <file.env>：结果放进全局数组 BUILD_ARGS
load_build_args() {
	[ -n "${1:-}" ] || { echo "load_build_args: 缺少 env 文件参数" >&2; return 1; }
	[ -f "$1" ] || { echo "load_build_args: 找不到 $1" >&2; return 1; }
	BUILD_ARGS=()
	local kv
	while IFS= read -r kv; do
		if [ -n "$kv" ]; then
			BUILD_ARGS+=(--build-arg "$kv")
		fi
	done < <(build_args "$1")
}

# branch_prefix：master 为空（tag 不带前缀），develop 用 dev，其余用分支名。
# CI 里 actions/checkout 是 detached HEAD，此时回落到短 commit id，否则 tag 会退化成 latest。
branch_prefix() {
	local prefix
	prefix="$(git branch --show-current 2>/dev/null || true)"
	[ -n "$prefix" ] || prefix="$(git rev-parse --short HEAD 2>/dev/null || echo dev)"
	case "$prefix" in
		master)  prefix= ;;
		develop) prefix=dev ;;
	esac
	printf '%s' "$prefix"
}

# docker_buildx <target> <image:tag> <platform> [额外参数...]
# 额外参数需含 --load 或 --push；CACHE_REF 非空时启用 registry cache
docker_buildx() {
	local target="$1" image="$2" platform="$3"
	shift 3
	local args=(--target "$target" -t "$image")
	# platform 为 local 时不传 --platform，交给 buildx 用宿主机架构
	if [ local != "$platform" ]; then
		args+=(--platform "$platform")
	fi
	if [ -n "${CACHE_REF:-}" ]; then
		args+=(--cache-from "type=registry,ref=$CACHE_REF" \
		       --cache-to "type=registry,ref=$CACHE_REF,mode=max")
	fi
	docker buildx build "${args[@]}" "${BUILD_ARGS[@]}" "$@" -f Dockerfile .
}
```

- [ ] **Step 3: 语法检查与行为验证**

Run（用真实调用方的 `set -euo pipefail` 环境验证）：
```bash
bash -n scripts/lib.sh && bash -c 'set -euo pipefail; . scripts/lib.sh
echo "1: $(to_tag A B)"
echo "2: $(to_tag "" 7.6.7 amd64)"
echo "3: $(to_tag)"
echo "4: $(to_tag feature/foo)"
echo "5: $(GITHUB_REPOSITORY_OWNER=DongYueZhao ec_image_name)"
[ -f build-args/ec/7.6.3.env ] && { load_build_args build-args/ec/7.6.3.env 2>/dev/null || true; echo "6: ${#BUILD_ARGS[@]}"; }
true'
```
Expected:
```
1: a-b
2: 7.6.7-amd64
3: latest
4: feature-foo
5: ghcr.io/dongyuezhao/easyconnect
```
第 2 行验证空词被跳过（分支前缀为空时不会多出前导 `-`），第 4 行验证分支名里的 `/` 被换成 `-`（否则 tag 非法），第 5 行验证镜像名全小写（owner 与产品名都转）。

第 6 行 `6: 14` 依赖 `build-args/ec/7.6.3.env`，该文件由 Task 2 生成，所以在 Task 1 落地时第 6 行不会出现，属预期（末尾 `true` 保证此时整条命令仍返回 0）；Task 2 完成后重跑本步应看到 `6: 14`。

- [ ] **Step 4: 确认 `.dockerignore` 内容**

Run: `grep -c . .dockerignore`
Expected: `10`（10 行非空规则）

- [ ] **Step 5: 提交**

```bash
git add .dockerignore scripts/lib.sh
git commit -m "build: 新增 .dockerignore 与 scripts/lib.sh 公共函数

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

## Task 2: build-args 重组为架构键 .env

**Files:**
- Create: `build-args/ec/7.6.3.env`、`build-args/ec/7.6.7.env`、`build-args/atrust/*.env`、`build-args/etrust/1.1.13.13_10782.env`
- Delete: `build-args/*.txt`（全部 32 个）

- [ ] **Step 1: 建目录并写 ec 与 etrust 的参数文件**

```bash
mkdir -p build-args/ec build-args/atrust build-args/etrust

cat > build-args/ec/7.6.3.env <<'EOF'
VPN_TYPE="EC_GUI"
VPN_URL_AMD64="https://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_01/EasyConnect_x64.deb"
VPN_URL_I386="https://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_01/EasyConnect_x86.deb"
VPN_URL_ARM64="https://download.sangfor.com.cn/download/product/sslvpn/SSLVPN%E4%BF%A1%E5%88%9B%E5%AE%A2%E6%88%B7%E7%AB%AF/%E7%BB%9F%E4%BF%A1UOS%20%E9%B2%B2%E9%B9%8F%20SSL%20VPN%E5%AE%A2%E6%88%B7%E7%AB%AF.zip"
VPN_DEB_PATH_ARM64="UOS_EasyConnect_arm64.deb"
VPN_URL_MIPS64LE="https://download.sangfor.com.cn/download/product/sslvpn/SSLVPN%E4%BF%A1%E5%88%9B%E5%AE%A2%E6%88%B7%E7%AB%AF/%E7%BB%9F%E4%BF%A1UOS%20%E9%BE%99%E8%8A%AF%20SSL%20VPN%E5%AE%A2%E6%88%B7%E7%AB%AF.zip"
VPN_DEB_PATH_MIPS64LE="02-升级包及安装文件/EasyConnect.deb"
EOF

cat > build-args/ec/7.6.7.env <<'EOF'
VPN_TYPE="EC_GUI"
VPN_URL_AMD64="https://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_767/EasyConnect_x64_7_6_7_3.deb"
VPN_URL_I386="https://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_767/EasyConnect_x86_7_6_7_3.deb"
VPN_URL_ARM64="https://download.sangfor.com.cn/download/product/sslvpn/SSLVPN%E4%BF%A1%E5%88%9B%E5%AE%A2%E6%88%B7%E7%AB%AF/%E7%BB%9F%E4%BF%A1UOS%20%E6%B5%B7%E6%80%9D%E9%BA%92%E9%BA%9F990%20SSL%20VPN%E5%AE%A2%E6%88%B7%E7%AB%AF.zip"
VPN_DEB_PATH_ARM64="02-升级包及安装文件/EasyConnect_UOS_arm64-20220302.deb"
VPN_URL_MIPS64LE="https://download.sangfor.com.cn/download/product/sslvpn/SSLVPN%E4%BF%A1%E5%88%9B%E5%AE%A2%E6%88%B7%E7%AB%AF/%E7%BB%9F%E4%BF%A1UOS%20%E9%BE%99%E8%8A%AF%20SSL%20VPN%E5%AE%A2%E6%88%B7%E7%AB%AF%EF%BC%88M767%E5%8F%8A%E4%BB%A5%E4%B8%8A%E7%89%88%E6%9C%AC%EF%BC%89.zip"
VPN_DEB_PATH_MIPS64LE="02-升级包及安装文件/EasyConnect_mips64.deb"
EOF

cat > build-args/etrust/1.1.13.13_10782.env <<'EOF'
VPN_TYPE="ETRUST"
GOOGLE_CHROME="1"
VPN_URL_AMD64="http://bj.bcebos.com/safe-sig/opinit/etrust_1.1.13.13_10782_amd64.deb"
EOF
```

- [ ] **Step 2: 写 atrust 的参数文件**

```bash
cat > build-args/atrust/2.2.16.env <<'EOF'
VPN_TYPE="ATRUST"
VPN_URL_AMD64="https://download.sangfor.com.cn/download/product/atrust/2.2.16/uos/aTrustInstaller_amd64.zip"
VPN_DEB_PATH_AMD64="aTrustInstaller_amd64.deb"
VPN_URL_ARM64="https://download.sangfor.com.cn/download/product/atrust/2.2.16/uos/aTrustInstaller_arm64.zip"
VPN_DEB_PATH_ARM64="aTrustInstaller_arm64.deb"
VPN_URL_MIPS64LE="https://download.sangfor.com.cn/download/product/atrust/2.2.16/uos/aTrustInstaller_mips64el.zip"
VPN_DEB_PATH_MIPS64LE="aTrustInstaller_mips64el.deb"
EOF

cat > build-args/atrust/2.3.10.65.env <<'EOF'
VPN_TYPE="ATRUST"
VPN_URL_AMD64="https://atrustcdn.sangfor.com/standard/linux/2.3.10.65/uos/amd64/aTrustInstaller_amd64.deb"
VPN_URL_ARM64="https://atrustcdn.sangfor.com/standard/linux/2.3.10.65/uos/arm64/aTrustInstaller_arm64.deb"
VPN_URL_MIPS64LE="https://atrustcdn.sangfor.com/standard/linux/2.3.10.65/uos/mips64el/aTrustInstaller_mips64el.deb"
EOF

cat > build-args/atrust/2.3.10_sp3.env <<'EOF'
VPN_TYPE="ATRUST"
VPN_URL_AMD64="https://download.sangfor.com.cn/download/product/atrust/2310/UOS/aTrustInstaller_amd64.deb"
VPN_URL_ARM64="https://download.sangfor.com.cn/download/product/atrust/2310/UOS/aTrustInstaller_arm64.deb"
VPN_URL_MIPS64LE="https://download.sangfor.com.cn/download/product/atrust/2310/UOS/aTrustInstaller_mips64el.deb"
EOF

cat > build-args/atrust/2.3.10_sp4.env <<'EOF'
VPN_TYPE="ATRUST"
VPN_URL_AMD64="https://download.sangfor.com.cn/download/product/atrust/2310/UOS/aTrustInstaller_amd64.deb"
VPN_URL_ARM64="https://download.sangfor.com.cn/download/product/atrust/2310/UOS/aTrustInstaller_arm64.deb"
VPN_URL_MIPS64LE="https://download.sangfor.com.cn/download/product/atrust/2310/UOS/aTrustInstaller_mips64el.deb"
EOF

cat > build-args/atrust/2.4.10.50.env <<'EOF'
VPN_TYPE="ATRUST"
VPN_URL_AMD64="https://atrustcdn.sangfor.com/standard/linux/2.4.10.50/uos/amd64/aTrustInstaller_amd64.deb"
VPN_URL_ARM64="https://atrustcdn.sangfor.com/standard/linux/2.4.10.50/uos/arm64/aTrustInstaller_arm64.deb"
VPN_URL_MIPS64LE="https://atrustcdn.sangfor.com/standard/linux/2.4.10.50/uos/mips64el/aTrustInstaller_mips64el.deb"
EOF

cat > build-args/atrust/2.5.16.20.env <<'EOF'
VPN_TYPE="ATRUST"
VPN_URL_AMD64="https://atrustcdn.sangfor.com/standard/linux/2.5.16.20/uos/amd64/aTrustInstaller_amd64.deb"
VPN_URL_ARM64="https://atrustcdn.sangfor.com/standard/linux/2.5.16.20/uos/arm64/aTrustInstaller_arm64.deb"
VPN_URL_MIPS64LE="https://atrustcdn.sangfor.com/standard/linux/2.5.16.20/uos/mips64el/aTrustInstaller_mips64el.deb"
EOF
```

- [ ] **Step 3: 删除旧的 32 个 .txt**

旧的 `*-other.txt`（给非 amd64/arm64 加 `EC_HOST`）和 `atrust-*.txt`（无版本号，实际指向 2.5.16.20）都被新方案吸收：架构由 BuildKit 的 `TARGETARCH` 决定，`get-echost-names.sh` 在 `EC_HOST` 为空时回落到 `TARGETARCH`（`add-qemu.sh` 只是消费 `EC_HOST`），版本号写进目录名。

注意 `atrust-2.3.10_sp4-*.txt` 里带着 `VPN_DEB_PATH`，但 URL 指向的是 `.deb` 而不是 `.zip`，`install-vpn-gui.sh` 会走 `unzip` 分支而失败。上游 `3cb2d5d` 修 sp3 时漏掉了 sp4，这里一并去掉三个 `VPN_DEB_PATH_*`，sp4 与 sp3 的 URL 完全相同，行为随之对齐。

```bash
git rm build-args/*.txt
```

- [ ] **Step 4: 校验**

```bash
ls build-args/*/*.env | wc -l
```
Expected: `9`

```bash
bash -c '. scripts/lib.sh && load_build_args build-args/ec/7.6.3.env && echo "${#BUILD_ARGS[@]}"'
```
Expected: `14`（7 个键：`VPN_TYPE` + 4 个 `VPN_URL_*` + 2 个 `VPN_DEB_PATH_*`；数组里 `--build-arg` 与 `KEY=VALUE` 交替，所以是键数的 2 倍）

- [ ] **Step 5: 提交**

```bash
git add build-args
git commit -m "refactor: build-args 改为按 产品/版本 分目录、按架构分键"
```

---

## Task 3: rootfs / examples / ci 目录归位

**Files:**
- Move: `docker-root-preinst/` → `rootfs/install/`
- Move: `docker-root/` → `rootfs/runtime/`
- Move: `macos_example.sh` → `examples/macos.sh`
- Move: `pkg_version.xml` → `ci/pkg_version.xml`

- [ ] **Step 1: 用 git mv 搬迁**

`docker-root-preinst` 里的 `loginctl` / `sysctl-hook` 必须在装 VPN 之前落地（VPN 的 postinst 会调 loginctl），所以叫 `install`；`docker-root` 是装完之后才需要的，叫 `runtime`。

```bash
mkdir -p rootfs examples ci
git mv docker-root-preinst rootfs/install
git mv docker-root rootfs/runtime
git mv macos_example.sh examples/macos.sh
git mv pkg_version.xml ci/pkg_version.xml
```

- [ ] **Step 2: 校验**

```bash
find rootfs -type f | sort
```
Expected（顺序一致，内容不限）:
```
rootfs/install/usr/bin/loginctl
rootfs/install/usr/sbin/sysctl-hook
rootfs/runtime/etc/danted.conf.sample
rootfs/runtime/etc/tinyproxy.conf
rootfs/runtime/usr/bin/xdg-open
...
rootfs/runtime/usr/share/sangfor/iptables-type
```

```bash
git status --short
```
Expected: 只有 `R`（rename）开头的条目，没有 `D`/`??`

- [ ] **Step 3: 提交**

```bash
git commit -m "refactor: rootfs 拆成 install/runtime，示例与 CI 元数据各自归位"
```

---

## Task 4: 重写 Dockerfile 为单文件多阶段

**Files:**
- Modify: `Dockerfile`（整体重写）、`build-scripts/install-vpn-gui.sh`、`build-scripts/get-echost-names.sh`
- Delete: `Dockerfile.build`、`Dockerfile.vncless`、`Dockerfile.cli`

阶段图：

```
build ──┬─→ apt-base ─→ apt-gui ─→ apt-vnc ─→ apt-vnc-selkies ─→ ec-vnc     (默认 target)
        │                                    └──────────────────→ trust-vnc
        │        └──────────────────────────────────────────────→ vncless
        └─→ apt-cli ──────────────────────────────────────────→ cli
```

- [ ] **Step 1: 写入第 1 段（语法声明 + build 阶段）**

把 `Dockerfile` 整体替换为下面的内容。先写这一段：

```dockerfile
# syntax=docker/dockerfile:1.7

ARG MIRROR_URL=http://ftp.cn.debian.org/debian/
ARG SECURITY_MIRROR_URL=http://mirrors.ustc.edu.cn/debian-security

# ----------------------------------------------------------- 编译辅助产物
FROM debian:bookworm-slim AS build

ARG MIRROR_URL
ARG SECURITY_MIRROR_URL
# EC_HOST 不声明就是空，交叉编译会静默退化成原生编译
ARG EC_HOST
# TARGETARCH 是 BuildKit 预定义 ARG，多平台构建时每个平台各取自己的值
ARG TARGETARCH
ARG http_proxy
ARG https_proxy

COPY build-scripts/config-apt.sh build-scripts/get-echost-names.sh /tmp/build-scripts/

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    . /tmp/build-scripts/config-apt.sh && \
    . /tmp/build-scripts/get-echost-names.sh && \
    rm -f /etc/apt/apt.conf.d/docker-clean && \
    echo 'Binary::apt::APT::Keep-Downloaded-Packages "true";' \
        > /etc/apt/apt.conf.d/keep-cache && \
    apt-get update && \
    apt-get install -y --no-install-recommends --no-install-suggests \
        ca-certificates busybox libssl-dev automake $ecgccpkg wget && \
    rm -rf /var/lib/apt/lists/*

# https://github.com/tinyproxy/tinyproxy/pull/211#issue-382736027
ARG TINYPROXY_COMMIT=991e47d8ebd4b12710828b2b486535e4c25ba26c

COPY fake-hwaddr fake-getlogin /tmp/src/

RUN --mount=type=cache,target=/tmp/dl,sharing=locked \
    mkdir -p /results/fake-hwaddr/usr/local/lib \
             /results/fake-getlogin/usr/local/lib \
             /results/tinyproxy-ws/usr/bin && \
    . /tmp/build-scripts/get-echost-names.sh && \
    cd /tmp/src/fake-hwaddr && CC="${ec_cc}" make clean all && \
        install -D fake-hwaddr.so /results/fake-hwaddr/usr/local/lib/fake-hwaddr.so && \
    cd /tmp/src/fake-getlogin && CC="${ec_cc}" make clean all && \
        install -D fake-getlogin.so /results/fake-getlogin/usr/local/lib/fake-getlogin.so && \
    wget -q -O /tmp/dl/tinyproxy.zip \
        "https://github.com/tinyproxy/tinyproxy/archive/${TINYPROXY_COMMIT}.zip" && \
    busybox unzip /tmp/dl/tinyproxy.zip -d /tmp/src && \
    cd "/tmp/src/tinyproxy-${TINYPROXY_COMMIT}" && \
    ./autogen.sh --prefix=/usr && make && \
    install -D src/tinyproxy /results/tinyproxy-ws/usr/bin/tinyproxy
```

- [ ] **Step 2: 追加第 2 段（apt-base / apt-gui / apt-vnc / apt-vncless / apt-cli）**

`/var/cache/apt` 走 cache mount 且落在挂载点里，所以下载的 .deb 不会进镜像层；`docker-clean` 和 `keep-cache` 写在 `/etc` 下会进层，是必需的。

```dockerfile
# --------------------------------------------------------------- 软件包层
FROM debian:bookworm-slim AS apt-base

ARG MIRROR_URL
ARG SECURITY_MIRROR_URL
ARG ANDROID_PATCH
ARG EC_HOST
# TARGETARCH 是 BuildKit 预定义 ARG，多平台构建时每个平台各取自己的值
ARG TARGETARCH
ARG http_proxy
ARG https_proxy

COPY build-scripts/config-apt.sh build-scripts/get-echost-names.sh \
     build-scripts/add-qemu.sh /tmp/build-scripts/

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    . /tmp/build-scripts/config-apt.sh && \
    . /tmp/build-scripts/get-echost-names.sh && \
    . /tmp/build-scripts/add-qemu.sh && \
    rm -f /etc/apt/apt.conf.d/docker-clean && \
    echo 'Binary::apt::APT::Keep-Downloaded-Packages "true";' \
        > /etc/apt/apt.conf.d/keep-cache && \
    apt-get update && \
    apt-get install -y --no-install-recommends --no-install-suggests \
        iptables dante-server busybox iproute2 tinyproxy-bin ca-certificates \
        socat wget libssl-dev $qemu_pkgs && \
    rm -rf /var/lib/apt/lists/* && \
    groupadd -r socks && useradd -r -g socks socks

# GUI 层：EC 与 ATRUST/ETRUST 的额外依赖取并集，这样 ec/trust 两个 target
# 能共用同一层缓存；多装的 Qt5/GTK3 只在 ATRUST 镜像里真正被用到。
FROM apt-base AS apt-gui

ARG EC_HOST
# TARGETARCH 是 BuildKit 预定义 ARG，多平台构建时每个平台各取自己的值
ARG TARGETARCH
ARG CHROMIUM
ARG GOOGLE_CHROME
ARG http_proxy
ARG https_proxy

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    . /tmp/build-scripts/get-echost-names.sh && \
    . /tmp/build-scripts/add-qemu.sh && \
    ec_arch="${EC_HOST:-$(dpkg --print-architecture)}" && \
    apt-get update && \
    apt-get install -y --no-install-recommends --no-install-suggests \
        libx11-xcb1 libnss3 libasound2 xclip libxtst6 libxss1 x11-utils \
        fonts-wqy-microhei flwm libxaw7 psmisc \
        libgtk2.0-0 libdbus-glib-1-2 libgconf-2-4 libnspr4:$ec_arch libnss3:$ec_arch \
        libssl1.1 libatk-bridge2.0-0 libgtk-3-0 libgbm1 libqt5x11extras5 procps \
        libqt5core5a libqt5network5 libqt5widgets5 libldap-2.4-2 stalonetray \
        libproxy1v5 $qemu_pkgs && \
    if [ -n "$CHROMIUM" ]; then \
        apt-get install -y --no-install-recommends --no-install-suggests chromium; \
    fi && \
    if [ -n "$GOOGLE_CHROME" ]; then \
        if [ amd64 = "${EC_HOST:-$(dpkg --print-architecture)}" ]; then \
            mkdir -p /etc/apt/sources.list.d && \
            wget -q -O /tmp/google-chrome.deb \
                https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb && \
            apt-get install -y --no-install-recommends --no-install-suggests \
                /tmp/google-chrome.deb && \
            rm -f /tmp/google-chrome.deb /etc/apt/sources.list.d/google-chrome.sources; \
        else \
            echo "apt-gui: google-chrome 官方源只有 amd64 包，跳过 GOOGLE_CHROME" >&2; \
        fi; \
    fi && \
    rm -rf /var/lib/apt/lists/*

FROM apt-gui AS apt-vnc

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    apt-get update && \
    apt-get install -y --no-install-recommends --no-install-suggests \
        tigervnc-standalone-server tigervnc-tools && \
    rm -rf /var/lib/apt/lists/*

# 无 VNC 变体：直接用 apt-gui，xmessage 由 x11-utils 提供，
# 不再需要旧 vncless Dockerfile 里 apt-get download + dpkg -x 的绕路。
FROM apt-gui AS apt-vncless

FROM apt-base AS apt-cli

RUN for command in ps kill killall; do \
        ln -s "$(which busybox)" /usr/local/bin/"${command}" || exit 1 ; \
    done
```

- [ ] **Step 3: 改 `build-scripts/install-vpn-gui.sh` 适配下载缓存与架构键**

三处改动，都在 `install-vpn-gui.sh`：

(a) 把 `cd /tmp` 换成可覆盖的下载目录，并把相对路径的 source 改成绝对路径：

```diff
-cd /tmp &&
-. ./build-scripts/get-echost-names.sh &&
+cd "${DL_DIR:-/tmp}" &&
+. /tmp/build-scripts/get-echost-names.sh &&
```

(b) 把写死的 `VPN_URL` 换成按架构挑选的键（`amd64`→`AMD64`、`arm64`→`ARM64`、`i386`→`I386`、`mips64le`→`MIPS64LE`）：

`dpkg --print-architecture` 报的是 Debian 架构名，`mips64el` 大写化会得到 `MIPS64EL`，而键名是 `MIPS64LE`，所以 mips64el 要单独映射。间接展开 `${!var}` 替代 `eval`，和 `scripts/lib.sh` 保持一致。

```diff
-if [ -z "${VPN_DEB_PATH}" ]; then
-	wget "${VPN_URL}" -O VPN.deb
-else
-	wget "${VPN_URL}" -O VPN.zip &&
-	busybox unzip -p VPN.zip "${VPN_DEB_PATH}" > VPN.deb &&
+ec_arch="${EC_HOST:-$(dpkg --print-architecture)}" &&
+case "$ec_arch" in
+	mips64el) ec_arch_key=MIPS64LE ;;
+	*)        ec_arch_key=$( printf %s "$ec_arch" | tr '[:lower:]' '[:upper:]' ) ;;
+esac &&
+ec_url_key="VPN_URL_${ec_arch_key}" &&
+ec_path_key="VPN_DEB_PATH_${ec_arch_key}" &&
+ec_vpn_url="${!ec_url_key}" &&
+ec_vpn_deb_path="${!ec_path_key}" &&
+if [ -z "${ec_vpn_url}" ]; then
+	echo "install-vpn-gui: 没有 ${ec_arch_key} 架构的 VPN_URL" >&2 &&
+	false
+fi &&
+if [ -z "${ec_vpn_deb_path}" ]; then
+	wget "${ec_vpn_url}" -O VPN.deb
+else
+	wget "${ec_vpn_url}" -O VPN.zip &&
+	busybox unzip -p VPN.zip "${ec_vpn_deb_path}" > VPN.deb &&
```

(c) 同文件后面那处相对路径调用改成绝对路径：

```diff
-extra_bins=EasyMonitor ./build-scripts/mk-qemu-wrapper.sh &&
+extra_bins=EasyMonitor /tmp/build-scripts/mk-qemu-wrapper.sh &&
```

(d) `build-scripts/get-echost-names.sh` 开头补上 `TARGETARCH` 回落与 `mips64le`→`mips64el` 映射。多平台构建时 `EC_HOST` 不可能是一个固定值，只有 BuildKit 的 `TARGETARCH` 会按平台各取各的；`dpkg` 又把 mips64le 叫 mips64el，而 `.env` 里的键是 `MIPS64LE`，两处命名都要对齐：

```diff
 #!/bin/sh
-if [ -z "$EC_HOST" -o "$(dpkg --print-architecture)" = "$EC_HOST" ]; then
+# EC_HOST 没显式传时回落到 BuildKit 的 TARGETARCH；dpkg 把 mips64le 叫 mips64el
+EC_HOST="${EC_HOST:-${TARGETARCH:-}}"
+if [ mips64le = "$EC_HOST" ]; then
+	EC_HOST=mips64el
+fi
+if [ -z "$EC_HOST" -o "$(dpkg --print-architecture)" = "$EC_HOST" ]; then
```

- [ ] **Step 4: 追加第 3 段（selkies + 客户端安装 + 四个 target）**

selkies 的包名用 **dpkg 架构**（`amd64`/`arm64`，不是 `aarch64`），release tag 不带 `v` 前缀，路径见 `/tmp/sk-native.md` 的一手文档。

```dockerfile
# --------------------------------------------------------------- Selkies
FROM apt-vnc AS apt-vnc-selkies

ARG SELKIES_VERSION=2.3.1
ARG http_proxy
ARG https_proxy

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/tmp/dl,sharing=locked \
    pkg="selkies-${SELKIES_VERSION}-$(dpkg --print-architecture).deb" && \
    wget -q -O "/tmp/dl/${pkg}" \
        "https://github.com/selkies-project/selkies/releases/download/${SELKIES_VERSION}/${pkg}" && \
    apt-get update && \
    apt-get install -y --no-install-recommends "/tmp/dl/${pkg}" && \
    rm -rf /var/lib/apt/lists/*

# ----------------------------------------------------------- 安装 VPN 客户端
FROM apt-vnc-selkies AS ec-vnc

ARG VPN_TYPE=EC_GUI
ARG ELECTRON_URL
ARG USE_VPN_ELECTRON
# 架构键：install-vpn-gui.sh 按 dpkg 架构挑一组，缺哪组就报错退出
ARG VPN_URL_AMD64
ARG VPN_URL_I386
ARG VPN_URL_ARM64
ARG VPN_URL_MIPS64LE
ARG VPN_DEB_PATH_AMD64
ARG VPN_DEB_PATH_I386
ARG VPN_DEB_PATH_ARM64
ARG VPN_DEB_PATH_MIPS64LE
# get-echost-names.sh 靠 EC_HOST 判断是否要套 qemu；不声明就是空，交叉构建会静默退化成原生编译
ARG EC_HOST
# TARGETARCH 是 BuildKit 预定义 ARG，多平台构建时每个平台各取自己的值
ARG TARGETARCH
ARG http_proxy
ARG https_proxy

COPY build-scripts/install-vpn-gui.sh build-scripts/mk-qemu-wrapper.sh \
     /tmp/build-scripts/
COPY rootfs/install /

RUN --mount=type=cache,target=/tmp/dl,sharing=locked \
    DL_DIR=/tmp/dl /tmp/build-scripts/install-vpn-gui.sh

COPY rootfs/runtime /
COPY --from=build /results/fake-hwaddr/ /results/fake-getlogin/ \
                  /results/tinyproxy-ws/ /

ENV PING_INTERVAL=1800

VOLUME /root/ /usr/share/sangfor/EasyConnect/resources/logs/

CMD ["start.sh"]

FROM apt-vnc-selkies AS trust-vnc

ARG VPN_TYPE=ATRUST
ARG ELECTRON_URL
ARG USE_VPN_ELECTRON
# 架构键：install-vpn-gui.sh 按 dpkg 架构挑一组，缺哪组就报错退出
ARG VPN_URL_AMD64
ARG VPN_URL_I386
ARG VPN_URL_ARM64
ARG VPN_URL_MIPS64LE
ARG VPN_DEB_PATH_AMD64
ARG VPN_DEB_PATH_I386
ARG VPN_DEB_PATH_ARM64
ARG VPN_DEB_PATH_MIPS64LE
# get-echost-names.sh 靠 EC_HOST 判断是否要套 qemu；不声明就是空，交叉构建会静默退化成原生编译
ARG EC_HOST
# TARGETARCH 是 BuildKit 预定义 ARG，多平台构建时每个平台各取自己的值
ARG TARGETARCH
ARG http_proxy
ARG https_proxy

COPY build-scripts/install-vpn-gui.sh build-scripts/mk-qemu-wrapper.sh \
     /tmp/build-scripts/
COPY rootfs/install /

RUN --mount=type=cache,target=/tmp/dl,sharing=locked \
    DL_DIR=/tmp/dl /tmp/build-scripts/install-vpn-gui.sh

COPY rootfs/runtime /
COPY --from=build /results/fake-hwaddr/ /results/fake-getlogin/ \
                  /results/tinyproxy-ws/ /

ENV PING_INTERVAL=1800

VOLUME /root/ /usr/share/sangfor/EasyConnect/resources/logs/

CMD ["start.sh"]

# 无 VNC：VPN_TYPE 由 .env 决定，EC 与 ATRUST 共用这一个 stage
FROM apt-vncless AS vncless

ARG VPN_TYPE=EC_GUI
ARG ELECTRON_URL
ARG USE_VPN_ELECTRON
# 架构键：install-vpn-gui.sh 按 dpkg 架构挑一组，缺哪组就报错退出
ARG VPN_URL_AMD64
ARG VPN_URL_I386
ARG VPN_URL_ARM64
ARG VPN_URL_MIPS64LE
ARG VPN_DEB_PATH_AMD64
ARG VPN_DEB_PATH_I386
ARG VPN_DEB_PATH_ARM64
ARG VPN_DEB_PATH_MIPS64LE
# get-echost-names.sh 靠 EC_HOST 判断是否要套 qemu；不声明就是空，交叉构建会静默退化成原生编译
ARG EC_HOST
# TARGETARCH 是 BuildKit 预定义 ARG，多平台构建时每个平台各取自己的值
ARG TARGETARCH
ARG http_proxy
ARG https_proxy

COPY build-scripts/install-vpn-gui.sh build-scripts/mk-qemu-wrapper.sh \
     /tmp/build-scripts/
COPY rootfs/install /

RUN --mount=type=cache,target=/tmp/dl,sharing=locked \
    DL_DIR=/tmp/dl /tmp/build-scripts/install-vpn-gui.sh

COPY rootfs/runtime /
COPY --from=build /results/fake-hwaddr/ /results/fake-getlogin/ \
                  /results/tinyproxy-ws/ /

ENV PING_INTERVAL=1800

VOLUME /root/ /usr/share/sangfor/EasyConnect/resources/logs/

CMD ["env", "TYPE=x11", "start.sh"]

FROM apt-cli AS cli

ARG EC_CLI_URL="https://github.com/shmilee/scripts/releases/download/v0.0.1/easyconn_7.6.8.2-ubuntu_amd64.deb"
ARG EC_763_URL="http://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_01/EasyConnect_x64.deb"
ARG EC_767_URL="http://download.sangfor.com.cn/download/product/sslvpn/pkg/linux_767/EasyConnect_x64_7_6_7_3.deb"
# get-echost-names.sh 靠 EC_HOST 判断是否要套 qemu；不声明就是空，交叉构建会静默退化成原生编译
ARG EC_HOST
# TARGETARCH 是 BuildKit 预定义 ARG，多平台构建时每个平台各取自己的值
ARG TARGETARCH
ARG http_proxy
ARG https_proxy

COPY build-scripts/mk-qemu-wrapper.sh /tmp/build-scripts/

# 在 /tmp/dl/cli 子目录里干活：/tmp/dl 是共享 cache mount，不能 rm -r *
RUN --mount=type=cache,target=/tmp/dl,sharing=locked \
    EC_DIR=/usr/share/sangfor/EasyConnect/resources && \
    mkdir -p /tmp/dl/cli && cd /tmp/dl/cli && \
    wget -q "${EC_CLI_URL}" -O easyconn.deb && \
    dpkg -x easyconn.deb easyconn && \
    bash -c "mkdir -p ${EC_DIR}/{bin,lib64,shell,logs}/" && \
    bash -c "cp easyconn/${EC_DIR}/bin/{CSClient,easyconn,ECAgent,svpnservice,ca.crt,cert.crt} \
               /${EC_DIR}/bin/" && \
    bash -c "chmod +xs ${EC_DIR}/bin/{CSClient,ECAgent,svpnservice}" && \
    extra_bins=easyconn /tmp/build-scripts/mk-qemu-wrapper.sh && \
    bash -c "cp easyconn/${EC_DIR}/lib64/lib{nspr4,nss3,nssutil3,plc4,plds4,smime3}.so \
               /${EC_DIR}/lib64/" && \
    cp easyconn/${EC_DIR}/shell/* ${EC_DIR}/shell/ && \
    chmod +x ${EC_DIR}/shell/* && \
    ln -s ${EC_DIR}/bin/easyconn /usr/local/bin/ && \
    cp -r easyconn/${EC_DIR}/conf ${EC_DIR}/conf_7.6.8 && \
    rm -rf /tmp/dl/cli && echo "EC_CLI" > /etc/vpn-type

RUN --mount=type=cache,target=/tmp/dl,sharing=locked \
    EC_DIR=/usr/share/sangfor/EasyConnect/resources && \
    mkdir -p /tmp/dl/cli && cd /tmp/dl/cli && \
    for ver in 7.6.3 7.6.7 ; do { \
        vername=EC_$( echo "$ver" | sed 's/\.//g' )_URL && \
        url="$(eval printf %s \"\$$vername\")" && \
        if [ -n "${url}" ]; then \
            wget -q "${url}" -O EasyConnect.deb && dpkg -x EasyConnect.deb ec && \
            cp -r ec/${EC_DIR}/conf ${EC_DIR}/conf_$ver || exit 1 ; \
        fi ; \
        rm -rf /tmp/dl/cli/* ; \
    } || exit 1 ; done && \
    rm -rf /tmp/dl/cli

RUN EC_DIR=/usr/share/sangfor/EasyConnect/resources && \
    for i in ${EC_DIR}/conf_*/; do \
        ln -s /root/.easyconn "$i/.easyconn" ; \
    done && touch /root/.easyconn

COPY rootfs/runtime /
COPY --from=build /results/fake-hwaddr/ /results/tinyproxy-ws/ /

ENV PING_INTERVAL=1800

VOLUME /root/ /usr/share/sangfor/EasyConnect/resources/logs/

CMD ["start.sh"]
```

- [ ] **Step 5: 删掉三个旧 Dockerfile**

```bash
git rm Dockerfile.build Dockerfile.vncless Dockerfile.cli
```

- [ ] **Step 6: 校验 Dockerfile 语法与阶段图**

```bash
docker buildx build --call=check -f Dockerfile .
```
Expected: 退出码 0，无 `Dockerfile parse error`；若有 `UndefinedVar` 警告，说明某个 stage 漏了 `ARG` 重新声明，按提示补上。

```bash
grep -n '^FROM' Dockerfile
```
Expected: 依次出现 `build`、`apt-base`、`apt-gui`、`apt-vnc`、`apt-vncless`、`apt-cli`、`apt-vnc-selkies`、`ec-vnc`、`trust-vnc`、`vncless`、`cli`，共 11 行。

```bash
bash -n build-scripts/install-vpn-gui.sh && echo OK
```
Expected: `OK`

- [ ] **Step 7: 提交**

```bash
git add Dockerfile build-scripts/install-vpn-gui.sh build-scripts/get-echost-names.sh
git commit -m "feat: Dockerfile 合并为单文件多阶段，产物层与软件包层分离"
```

---

## Task 5: start.sh 换成 Selkies，删掉 noVNC 残留

**Files:**
- Modify: `rootfs/runtime/usr/local/bin/start.sh:172-176`
- Delete: `rootfs/runtime/usr/local/bin/novnc-min-size.sh`、`rootfs/runtime/usr/local/bin/novnc-easy-novnc.sh`、`rootfs/runtime/etc/tinyproxy-novnc.conf`

- [ ] **Step 1: 替换 start.sh 里的 noVNC 启动块**

`rootfs/runtime/usr/local/bin/start.sh` 第 172–176 行：

```diff
-	# 环境变量USE_NOVNC不为空时，启动 easy-novnc
-	if [ -n "$USE_NOVNC" ]; then
-		open_port 8080
-		novnc
-	fi
+	# 环境变量USE_SELKIES不为空时，启动 selkies
+	if [ -n "$USE_SELKIES" ]; then
+		open_port 8080
+		if [ -n "$PASSWORD" ]; then
+			selkies --public --port=8080 --enable-https=false &
+		else
+			selkies --public --port=8080 --enable-https=false --enable-basic-auth=false &
+		fi
+	fi
```

`selkies` 默认监听 TCP/WebSocket，不需要再单独跑 websockify；`--public` 让它监听所有网卡而不是仅 loopback；`--enable-https=false` 保持纯 HTTP，和旧 noVNC 行为一致。

- [ ] **Step 2: 删掉 noVNC 相关文件**

```bash
git rm rootfs/runtime/usr/local/bin/novnc-min-size.sh \
       rootfs/runtime/usr/local/bin/novnc-easy-novnc.sh \
       rootfs/runtime/etc/tinyproxy-novnc.conf
```

- [ ] **Step 3: 校验**

```bash
bash -n rootfs/runtime/usr/local/bin/start.sh && echo OK
```
Expected: `OK`

```bash
grep -rn -i novnc --exclude-dir=.git --exclude-dir=docs . || echo "no novnc left"
```
Expected: `no novnc left`

- [ ] **Step 4: 提交**

```bash
git add rootfs
git commit -m "feat: noVNC 替换为 selkies，USE_NOVNC 改名为 USE_SELKIES"
```

---

## Task 6: Makefile + scripts/build.sh（本地单镜像构建）

**Files:**
- Create: `Makefile`
- Create: `scripts/build.sh`

- [ ] **Step 1: 写 `scripts/build.sh`**

```bash
#!/usr/bin/env bash
# 构建单个镜像。参数全部走环境变量，由 Makefile 传入。
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=lib.sh
. scripts/lib.sh

: "${PRODUCT:=ec}"
: "${VERSION:=7.6.7}"
: "${FLAVOR:=vnc}"
: "${ARCH:=local}"
: "${IMAGE:=}"
: "${TAG:=}"
: "${CACHE_REF:=}"
: "${PUSH:=0}"

# 产品目录名 → 镜像名（ec 目录对应 easyconnect 镜像，其余同名）
case "$PRODUCT" in
	ec)     image="$(ec_image_name)" ;;
	atrust) image="$(atrust_image_name)" ;;
	etrust) image="$(etrust_image_name)" ;;
	*)      echo "build.sh: 未知 PRODUCT=$PRODUCT（可选 ec/atrust/etrust）" >&2
	        exit 1 ;;
esac

# cli 镜像不装 VPN 客户端，没有对应的 .env
if [ cli = "$FLAVOR" ]; then
	BUILD_ARGS=()
else
	env_file="build-args/${PRODUCT}/${VERSION}.env"
	[ -f "$env_file" ] || { echo "build.sh: 找不到 $env_file" >&2; exit 1; }
	load_build_args "$env_file"
fi

prefix="$(branch_prefix)"

# FLAVOR → stage target
case "$FLAVOR" in
	vnc)
		case "$PRODUCT" in
			ec) target=ec-vnc ;;
			*)  target=trust-vnc ;;
		esac ;;
	vncless)
		target=vncless ;;
	cli)
		target=cli ;;
	*)
		echo "build.sh: 未知 FLAVOR=$FLAVOR（可选 vnc/vncless/cli）" >&2
		exit 1 ;;
esac

# tag 片段：ec 带版本号（7.6.7 / vncless-7.6.7），aTrust/eTrust 不带（atrust[-vncless]）
tag_parts=()
case "$FLAVOR" in
	vnc)
		if [ ec = "$PRODUCT" ]; then tag_parts=("$VERSION"); fi ;;
	vncless)
		if [ ec = "$PRODUCT" ]; then
			tag_parts=(vncless "$VERSION")
		else
			tag_parts=(vncless)
		fi ;;
	cli)
		tag_parts=(cli) ;;
esac

[ -n "$IMAGE" ] || IMAGE="$image:$(to_tag "$prefix" "${tag_parts[@]}")"
if [ -n "$TAG" ]; then IMAGE="$image:$TAG"; fi

platform="$ARCH"
[ local = "$platform" ] || platform="linux/$platform"

# vnc 镜像只发 amd64/arm64：selkies 的 .deb 只有这两种架构
if [ vnc = "$FLAVOR" ] && [ local != "$ARCH" ]; then
	case "$platform" in
		linux/amd64 | linux/arm64 ) ;;
		*) echo "build.sh: FLAVOR=vnc 只支持 amd64 与 arm64（得到 ARCH=$ARCH）" >&2
		   exit 1 ;;
	esac
fi

# cli 只有 amd64 的 deb，其他架构构建出来也跑不起来，直接拒绝
if [ cli = "$FLAVOR" ] && [ local != "$ARCH" ] && [ amd64 != "$ARCH" ]; then
	echo "build.sh: FLAVOR=cli 只支持 amd64（得到 ARCH=$ARCH）" >&2
	exit 1
fi

out=(--load)
if [ 1 = "$PUSH" ]; then out=(--push); fi

echo "build.sh: target=$target image=$IMAGE platform=$platform" >&2
docker_buildx "$target" "$IMAGE" "$platform" "${out[@]}"
```

- [ ] **Step 2: 写 `Makefile`**

```makefile
# 本地构建入口。真实逻辑在 scripts/ 下，这里只做参数分发。
SHELL := /bin/bash

ARCH ?= amd64
TAG  ?=
PUSH ?= 0
CACHE_REF ?=

# 各产品/版本的默认版本号
VERSION        ?= 7.6.7
ATRUST_VERSION ?= 2.5.16.20
ETRUST_VERSION ?= 1.1.13.13_10782

# 可选的构建参数：非空时装 chromium / Google Chrome（GOOGLE_CHROME 只有 amd64 包）
CHROMIUM       ?=
GOOGLE_CHROME  ?=
export CHROMIUM
export GOOGLE_CHROME

.PHONY: vnc vncless atrust atrust-vncless etrust etrust-vncless cli build-all check help

# 裸跑 make 不该直接开始构建镜像
.DEFAULT_GOAL := help

# 例：make vnc VERSION=7.6.7 ARCH=arm64 TAG=7.6.7-arm64
# 注意：atrust/etrust 的版本号用 ATRUST_VERSION/ETRUST_VERSION，VERSION 对它们无效
vnc:
	@PRODUCT=ec VERSION='$(VERSION)' FLAVOR=vnc ARCH='$(ARCH)' TAG='$(TAG)' \
	 PUSH='$(PUSH)' CACHE_REF='$(CACHE_REF)' ./scripts/build.sh

vncless:
	@PRODUCT=ec VERSION='$(VERSION)' FLAVOR=vncless ARCH='$(ARCH)' TAG='$(TAG)' \
	 PUSH='$(PUSH)' CACHE_REF='$(CACHE_REF)' ./scripts/build.sh

atrust:
	@PRODUCT=atrust VERSION='$(ATRUST_VERSION)' FLAVOR=vnc ARCH='$(ARCH)' TAG='$(TAG)' \
	 PUSH='$(PUSH)' CACHE_REF='$(CACHE_REF)' ./scripts/build.sh

atrust-vncless:
	@PRODUCT=atrust VERSION='$(ATRUST_VERSION)' FLAVOR=vncless ARCH='$(ARCH)' TAG='$(TAG)' \
	 PUSH='$(PUSH)' CACHE_REF='$(CACHE_REF)' ./scripts/build.sh

etrust:
	@PRODUCT=etrust VERSION='$(ETRUST_VERSION)' FLAVOR=vnc ARCH='$(ARCH)' TAG='$(TAG)' \
	 PUSH='$(PUSH)' CACHE_REF='$(CACHE_REF)' ./scripts/build.sh

etrust-vncless:
	@PRODUCT=etrust VERSION='$(ETRUST_VERSION)' FLAVOR=vncless ARCH='$(ARCH)' TAG='$(TAG)' \
	 PUSH='$(PUSH)' CACHE_REF='$(CACHE_REF)' ./scripts/build.sh

cli:
	@PRODUCT=ec FLAVOR=cli ARCH='$(ARCH)' TAG='$(TAG)' \
	 PUSH='$(PUSH)' CACHE_REF='$(CACHE_REF)' ./scripts/build.sh

# 全矩阵构建并推送（多平台直推 manifest list）
# 多平台 --load 不支持，所以这里默认 PUSH=1；命令行显式给 PUSH=0 仍可覆盖
build-all: PUSH = 1
build-all:
	@PUSH='$(PUSH)' CACHE_REF='$(CACHE_REF)' ./scripts/build-all.sh

# 只做 Dockerfile 静态检查，不实际构建
check:
	@docker buildx build --call=check -f Dockerfile .

help:
	@printf '  make vnc VERSION=7.6.7 [ARCH=amd64] [TAG=..] [PUSH=1]\n'
	@printf '  make vncless VERSION=7.6.3 ARCH=mips64le\n'
	@printf '  make atrust | atrust-vncless | etrust | etrust-vncless | cli\n'
	@printf '  make build-all | check\n'
```

- [ ] **Step 3: 赋可执行权限并校验**

```bash
chmod +x scripts/build.sh
bash -n scripts/build.sh && make -n vnc
```
Expected: `bash -n` 静默通过；`make -n vnc` 打印出带 `PRODUCT=ec VERSION='7.6.7' FLAVOR=vnc ARCH='amd64'` 的 `./scripts/build.sh` 命令行。

```bash
make help
```
Expected: 打印四行用法。

- [ ] **Step 4: 提交**

```bash
git add Makefile scripts/build.sh
git commit -m "feat: 用 Makefile + scripts/build.sh 作为本地构建入口"
```

---

## Task 7: scripts/build-all.sh + scripts/ci-build-push.sh

**Files:**
- Create: `scripts/build-all.sh`
- Create: `scripts/ci-build-push.sh`

- [ ] **Step 1: 写 `scripts/build-all.sh`（全矩阵构建并推送）**

```bash
#!/usr/bin/env bash
# 全矩阵构建：每个 (产品, 版本, 变体) 一次多平台 buildx build。
# PUSH=1 直推 manifest list；PUSH=0 仅本地加载（此时只允许单平台）。
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=lib.sh
. scripts/lib.sh

: "${PUSH:=1}"
: "${VNC_PLATFORMS:=linux/amd64,linux/arm64}"
: "${EC_ALL_PLATFORMS:=linux/amd64,linux/arm64,linux/i386,linux/mips64le}"
# aTrust 有 amd64/arm64/mips64le 的包
: "${ATRUST_PLATFORMS:=linux/amd64,linux/arm64,linux/mips64le}"

prefix="$(branch_prefix)"

# one <image> <target> <platform> <env_file|-> <tag 词...>
one() {
	local image="$1" target="$2" platform="$3" env_file="$4"
	shift 4
	if [ 1 != "$PUSH" ] && [ "${platform#*,}" != "$platform" ]; then
		echo "build-all: 多平台 $platform 需要 PUSH=1（--load 不支持多平台）" >&2
		return 1
	fi
	if [ - = "$env_file" ]; then
		BUILD_ARGS=()
	else
		load_build_args "$env_file"
	fi
	local out=(--load)
	if [ 1 = "$PUSH" ]; then out=(--push); fi
	docker_buildx "$target" "${image}:$(to_tag "$@")" "$platform" "${out[@]}"
}

ec_image="$(ec_image_name)"
atrust_image="$(atrust_image_name)"
etrust_image="$(etrust_image_name)"

# --- EasyConnect：vnc 只发 amd64/arm64，vncless 保留全部四个架构
for ver in 7.6.3 7.6.7; do
	one "$ec_image" ec-vnc "$VNC_PLATFORMS" "build-args/ec/${ver}.env" "$prefix" "$ver"
	one "$ec_image" vncless "$EC_ALL_PLATFORMS" "build-args/ec/${ver}.env" "$prefix" vncless "$ver"
done
# 7.6.7 同时是 latest
one "$ec_image" ec-vnc "$VNC_PLATFORMS" "build-args/ec/7.6.7.env" "$prefix"
one "$ec_image" vncless "$EC_ALL_PLATFORMS" "build-args/ec/7.6.7.env" "$prefix" vncless
one "$ec_image" cli linux/amd64 - "$prefix" cli

# --- aTrust / eTrust：无版本号 tag，vnc 只发 amd64/arm64
one "$atrust_image" trust-vnc "$VNC_PLATFORMS" "build-args/atrust/2.5.16.20.env" "$prefix"
one "$atrust_image" vncless "$ATRUST_PLATFORMS" "build-args/atrust/2.5.16.20.env" "$prefix" vncless
one "$etrust_image" trust-vnc linux/amd64 "build-args/etrust/1.1.13.13_10782.env" "$prefix"
one "$etrust_image" vncless linux/amd64 "build-args/etrust/1.1.13.13_10782.env" "$prefix" vncless
```

- [ ] **Step 2: 写 `scripts/ci-build-push.sh`（薄封装）**

登录、qemu、buildx 都由 workflow 的准备步骤完成，这里只把 `PUSH` 打开后转交 `build-all.sh`。

```bash
#!/usr/bin/env bash
# CI 入口：登录由 workflow 完成，这里只负责全矩阵构建推送
set -euo pipefail

cd "$(dirname "$0")/.."
export PUSH=1
exec ./scripts/build-all.sh
```

- [ ] **Step 3: 校验**

```bash
chmod +x scripts/build-all.sh scripts/ci-build-push.sh
bash -n scripts/build-all.sh && bash -n scripts/ci-build-push.sh && echo OK
```
Expected: `OK`

```bash
GITHUB_REPOSITORY_OWNER=dongyuezhao bash -c \
  'set -e; . scripts/lib.sh; echo "$(to_tag "" 7.6.7) / $(to_tag "" vncless 7.6.7) / $(to_tag "" cli)"'
```
Expected: `7.6.7 / vncless-7.6.7 / cli`

- [ ] **Step 4: 提交**

```bash
git add scripts/build-all.sh scripts/ci-build-push.sh
git commit -m "feat: 全量构建与 CI 推送脚本，多平台一次直推 manifest list"
```

---

## Task 8: CI 瘦身

**Files:**
- Modify: `.github/actions/build-and-push-docker-image/action.yml`（整体重写，227 行 → 约 60 行）
- Modify: `.github/workflows/build-and-push-docker-image.yml`
- Modify: `.github/workflows/check-easyconnect-versions.yml:26,33`

- [ ] **Step 1: 重写 action.yml**

```yaml
name: Build and Push Docker Image
description: Build and Push Docker Image to GitHub Container Registry
inputs:
  registry:
    description: 'Image registry, empty means ghcr.io'
    required: false
    default: ''
  registry_username:
    description: 'Username for image registry, empty means github.actor'
    required: false
    default: ''
  registry_password:
    description: 'Password for image registry, empty means github.token'
    required: false
    default: ''
  cache_ref:
    description: 'Registry cache ref, empty disables cache'
    required: false
    default: ''
  vnc_platforms:
    description: 'Platforms of the vnc images (ec/atrust/etrust), empty means the script default'
    required: false
    default: ''
  ec_all_platforms:
    description: 'Platforms of the easyconnect vncless image, empty means the script default'
    required: false
    default: ''
runs:
  using: 'composite'
  steps:
    - name: Checkout
      uses: actions/checkout@v4

    - name: Set up QEMU
      uses: docker/setup-qemu-action@v3

    - name: Set up Docker Buildx
      uses: docker/setup-buildx-action@v3

    - name: Login to image registry
      uses: docker/login-action@v3
      with:
        registry: ${{ inputs.registry || 'ghcr.io' }}
        username: ${{ inputs.registry_username || github.actor }}
        password: ${{ inputs.registry_password || github.token }}

    - name: Build and push
      shell: bash
      env:
        REGISTRY: ${{ inputs.registry }}
        CACHE_REF: ${{ inputs.cache_ref }}
        VNC_PLATFORMS: ${{ inputs.vnc_platforms }}
        EC_ALL_PLATFORMS: ${{ inputs.ec_all_platforms }}
      run: ./scripts/ci-build-push.sh
```

镜像名不再由 action 拼装：`scripts/ci-build-push.sh` 用 `REGISTRY` + `GITHUB_REPOSITORY_OWNER` 推导，和原来 `<registry>/<owner>/<product>` 的结果一致。原来的 `to-tag`、`delete_tag`、`docker manifest`、`docker image rm` 全部消失。

平台默认值只留在 `build-all.sh`（`: "${VNC_PLATFORMS:=…}"`），action 的两个平台输入默认为空串，避免两处各写一份、改脚本却不生效。`docker_buildx` 会把 `CACHE_REF` 转小写（ghcr 要求），仓库改名成混合大小写时不会在第一个镜像上就 `invalid reference format`。

- [ ] **Step 2: 改 workflow**

`.github/workflows/build-and-push-docker-image.yml` 的 job 两步即可，并打开 registry cache：

```yaml
name: Build And Push Docker Image

on: workflow_dispatch

permissions:
  contents: read
  packages: write

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
    - uses: ./.github/actions/build-and-push-docker-image
      with:
        cache_ref: ghcr.io/${{ github.repository }}/buildcache
```

- [ ] **Step 3: 改 pkg_version.xml 路径**

`.github/workflows/check-easyconnect-versions.yml` 三处改动：`actions/checkout@v2` → `v4`，以及两处 `pkg_version.xml` 路径：

```diff
-        uses: actions/checkout@v2
+        uses: actions/checkout@v4
```

```diff
-          wget http://download.sangfor.com.cn/download/product/sslvpn/pkg/pkg_version.xml -O pkg_version_remote.xml
-          if diff pkg_version.xml pkg_version_remote.xml >/dev/null; then
+          wget http://download.sangfor.com.cn/download/product/sslvpn/pkg/pkg_version.xml -O pkg_version_remote.xml
+          if diff ci/pkg_version.xml pkg_version_remote.xml >/dev/null; then
```

```diff
-          cp pkg_version_remote.xml pkg_version.xml
-          git add pkg_version.xml
+          cp pkg_version_remote.xml ci/pkg_version.xml
+          git add ci/pkg_version.xml
```

- [ ] **Step 4: 校验**

```bash
python3 -c "import yaml,sys; [yaml.safe_load(open(f)) for f in sys.argv[1:]]" \
  .github/workflows/*.yml .github/actions/build-and-push-docker-image/action.yml && echo OK
```
Expected: `OK`

```bash
grep -c 'delete_tag\|docker manifest' .github/actions/build-and-push-docker-image/action.yml || echo 0
```
Expected: `0`

- [ ] **Step 5: 提交**

```bash
git add .github
git commit -m "ci: action 瘦身为脚本调用，多平台直推 manifest list 并启用 registry cache"
```

---

## Task 9: 文档同步

**Files:**
- Modify: `doc/build.md`（整体重写）
- Modify: `doc/development.md:18-36,62`
- Modify: `doc/usage.md:77,113-115`
- Modify: `README.md:64`
- Modify: `docker-compose.yml:11-18`

- [ ] **Step 1: 重写 `doc/build.md`**

```markdown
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

tag 由当前分支加版本号拼出，用 `-` 连接：`master` 分支没有前缀，`develop` 用 `dev`，其他分支用分支名，CI 里是 detached HEAD 时用短 commit id。EasyConnect 的 tag 带版本号（`7.6.7`、`vncless-7.6.7`），aTrust / eTrust 不带（`atrust`、`atrust-vncless`），`cli` 是 `cli`，`7.6.7` 同时是 `latest`。`TAG` 可整体覆盖。

## 用 make 构建（推荐）

```bash
make vnc VERSION=7.6.7                        # easyconnect:7.6.7
make vncless VERSION=7.6.3 ARCH=mips64le      # easyconnect:vncless-7.6.3
make atrust                                   # atrust（版本取 ATRUST_VERSION，tag 不带版本号）
make atrust-vncless                           # atrust:vncless
make etrust ETRUST_VERSION=1.1.13.13_10782    # etrust
make etrust-vncless                           # etrust:vncless
make cli
make build-all                                # 全矩阵，多平台直推（已默认 PUSH=1）
make check                                    # 只做 Dockerfile 静态检查
```

`ARCH` 默认为 `amd64`，可写 `arm64`、`i386`、`mips64le`；`PUSH=1` 改为推送而非本地 `--load`（`build-all` 因为要出多平台 manifest list，必须为 1，已默认打开）。`make vnc ARCH=i386` 与 `ARCH=mips64le` 会直接报错退出（VNC 镜像不再支持这两个架构），`vncless` 与 `cli` 不受限。

## 构建参数

参数按 `产品/版本` 放在 [`build-args/`](../build-args/) 下，一个 `.env` 文件对应一个镜像。URL 类参数按架构加后缀（`VPN_URL_AMD64`、`VPN_URL_ARM64`、`VPN_URL_I386`、`VPN_URL_MIPS64LE`），构建时由 `TARGETARCH` 自动挑选，因此一次多平台构建只需一个 `.env`。

- `VPN_TYPE`: `EC_GUI`（默认）、`ATRUST`、`ETRUST`
- `VPN_URL_<ARCH>`（仅图形界面版）: deb 包下载地址（`VPN_DEB_PATH_<ARCH>` 非空时则是 zip 包地址）
- `VPN_DEB_PATH_<ARCH>`（仅图形界面版）: zip 包中 deb 包的路径，见 <https://github.com/Hagb/docker-easyconnect/issues/25#issuecomment-1233369467>
- `GOOGLE_CHROME`: 默认为空，不为空时安装 Google Chrome，用于 web 认证
- `CHROMIUM`: 默认为空，不为空时安装 chromium，用于 web 认证
- `ELECTRON_URL` / `USE_VPN_ELECTRON`（仅图形界面版）: 在非 amd64 架构上把 EasyConnect 前端自带的 electron 换成可原生执行的 electron。各架构已在 `install-vpn-gui.sh` 中预设，`ELECTRON_URL` 仅用于覆盖；EasyConnect 自带的 electron 是 v1.6.7，为兼容性应只用 v1.x.xx；暂不适用于 aTrust。`USE_VPN_ELECTRON` 是反向开关：在原生架构上它不为空时保留 EasyConnect 自带的 electron，不替换
- `SELKIES_VERSION`: selkies 版本，默认 `2.3.1`

以下参数不在 `.env` 里，按需 `--build-arg` 传入：

- `EC_HOST`: EasyConnect deb 包的架构，默认为空表示与容器运行架构一致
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
```

`ARCH` 默认为 `amd64`，可写 `arm64`、`i386`、`mips64le`；`PUSH=1` 改为推送而非本地 `--load`（`build-all` 因为要出多平台 manifest list，必须为 1，已默认打开）。`make vnc ARCH=i386` 与 `ARCH=mips64le` 会直接报错退出（VNC 镜像不再支持这两个架构），`vncless` 与 `cli` 不受限。

## 构建参数

参数按 `产品/版本` 放在 [`build-args/`](../build-args/) 下，一个 `.env` 文件对应一个镜像。URL 类参数按架构加后缀（`VPN_URL_AMD64`、`VPN_URL_ARM64`、`VPN_URL_I386`、`VPN_URL_MIPS64LE`），构建时由 `TARGETARCH` 自动挑选，因此一次多平台构建只需一个 `.env`。

- `VPN_TYPE`: `EC_GUI`（默认）、`ATRUST`、`ETRUST`
- `VPN_URL_<ARCH>`（仅图形界面版）: deb 包下载地址（`VPN_DEB_PATH_<ARCH>` 非空时则是 zip 包地址）
- `VPN_DEB_PATH_<ARCH>`（仅图形界面版）: zip 包中 deb 包的路径，见 <https://github.com/Hagb/docker-easyconnect/issues/25#issuecomment-1233369467>
- `GOOGLE_CHROME`: 默认为空，不为空时安装 Google Chrome，用于 web 认证
- `CHROMIUM`: 默认为空，不为空时安装 chromium，用于 web 认证
- `ELECTRON_URL` / `USE_VPN_ELECTRON`（仅图形界面版）: 在非 amd64 架构上把 EasyConnect 前端自带的 electron 换成可原生执行的 electron。各架构已在 `install-vpn-gui.sh` 中预设，`ELECTRON_URL` 仅用于覆盖；EasyConnect 自带的 electron 是 v1.6.7，为兼容性应只用 v1.x.xx；暂不适用于 aTrust。`USE_VPN_ELECTRON` 是反向开关：在原生架构上它不为空时保留 EasyConnect 自带的 electron，不替换
- `SELKIES_VERSION`: selkies 版本，默认 `2.3.1`

以下参数不在 `.env` 里，按需 `--build-arg` 传入：

- `EC_HOST`: EasyConnect deb 包的架构，默认为空表示与容器运行架构一致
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
```

`ARCH` 默认为 `amd64`，可写 `arm64`、`i386`、`mips64le`；`TAG` 可覆盖自动推导的 tag；`PUSH=1` 改为推送而非本地 `--load`；`CHROMIUM=1` / `GOOGLE_CHROME=1` 非空时透传成同名 build-arg。`make vnc ARCH=i386` 与 `ARCH=mips64le` 会直接报错退出（VNC 镜像不再支持这两个架构），`vncless` 与 `cli` 不受限。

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
```

- [ ] **Step 2: 改 `doc/development.md` 的目录树**

第 17–25 行替换为：

```
├─ Dockerfile:    全部镜像的 dockerfile，多阶段，用 --target 选择版本类型
├─ Makefile:      本地构建入口
├─ rootfs:        要添加到镜像根目录的静态文件
│  ├─ install:    安装 VPN 之前就要落地的文件（loginctl、sysctl hook）
│  └─ runtime:    安装 VPN 之后才需要的文件
│     ├─ etc
│     │  ├─ danted.conf.sample: danted 配置，容器启动时其副本会被进一步配置
│     │  └─ tinyproxy.conf:     用于作为 http 代理的 tinyproxy 配置文件
```

第 35–36 行（两个 novnc 脚本）整行删除。

第 62 行的链接改路径：

```diff
-（见于 [`docker-root/usr/local/bin/detect-route.sh`](../docker-root/usr/local/bin/detect-route.sh)）
+（见于 [`rootfs/runtime/usr/local/bin/detect-route.sh`](../rootfs/runtime/usr/local/bin/detect-route.sh)）
```

- [ ] **Step 3: 改 `doc/usage.md`**

第 77 行：

```diff
-- `USE_NOVNC`: 默认为空，不为空时会启动 noVNC 服务，可供用户在浏览器中访问 VPN 的图形界面，端口为 8080， 可用 -p 参数转发。
+- `USE_SELKIES`: 默认为空，不为空时会启动 [selkies](https://github.com/selkies-project/selkies) 服务，可供用户在浏览器中访问 VPN 的图形界面，端口为 8080，可用 -p 参数转发。
```

第 113–115 行的整节替换为：

```markdown
### selkies（仅限带 VNC 的图形界面版）

带 VNC 的版本中，环境变量 `USE_SELKIES` 不留空会在 `8080` 端口开启 selkies 的 web 服务。`PASSWORD` 不为空时 selkies 会要求登录，为空时关闭 basic auth 直接可访问。
```

- [ ] **Step 4: 改 `README.md` 与 `docker-compose.yml`**

`README.md` 第 64 行的链接改路径：

```diff
-([docker-root/usr/local/bin/start-sangfor.sh](docker-root/usr/local/bin/start-sangfor.sh))
+([rootfs/runtime/usr/local/bin/start-sangfor.sh](rootfs/runtime/usr/local/bin/start-sangfor.sh))
```

`docker-compose.yml` 补 selkies 示例（环境变量 + 端口）：

```diff
         environment:
           - URLWIN=1
           - PASSWORD=xxxx
+          - USE_SELKIES=1
         ports:
           - "127.0.0.1:5901:5901"
           - "127.0.0.1:1080:1080"
           - "127.0.0.1:8888:8888"
+          - "127.0.0.1:8080:8080"
```

- [ ] **Step 5: 校验并提交**

```bash
grep -rn -i "novnc" --exclude-dir=.git --exclude-dir=docs . || echo "no novnc left"
grep -rn "Dockerfile\.\(build\|cli\|vncless\)\|docker-root" --exclude-dir=.git --exclude-dir=docs . || echo "no stale refs"
python3 -c "import yaml; yaml.safe_load(open('docker-compose.yml'))" && echo "compose OK"
```
Expected: 三行分别是 `no novnc left`、`no stale refs`、`compose OK`

```bash
git add doc README.md docker-compose.yml
git commit -m "docs: 同步多阶段构建、selkies 与目录结构调整"
```

---

## Task 10: 端到端验证

**Files:** 无（只跑命令）

- [ ] **Step 1: Dockerfile 静态检查**

```bash
make check
```
Expected: 退出码 0，无 parse error / UndefinedVar

- [ ] **Step 2: 构建并运行 vnc，验证 selkies**

```bash
make vnc VERSION=7.6.7
docker run -d --rm --name ec-vnc-test \
  --device /dev/net/tun --cap-add NET_ADMIN \
  -e USE_SELKIES=1 -p 127.0.0.1:18080:8080 easyconnect:7.6.7
sleep 25
curl -sS -o /dev/null -w 'selkies http=%{http_code}\n' http://127.0.0.1:18080/
docker exec ec-vnc-test sh -c 'cat /etc/vpn-type; selkies --version'
docker rm -f ec-vnc-test
```
Expected: `selkies http=200`（未设 `PASSWORD` 时关闭了 basic auth）；`/etc/vpn-type` 为 `EC_GUI`；`selkies --version` 打印 `2.3.1`

- [ ] **Step 3: 验证 vncless / cli / atrust 都能构建**

```bash
make vncless VERSION=7.6.7
make cli
make atrust
```
Expected: 三条命令都退出码 0，末尾打印 `build.sh: target=... image=... platform=...`

- [ ] **Step 4: 验证 vnc 拒绝 i386 / mips64le**

```bash
make vnc VERSION=7.6.7 ARCH=i386 ; echo "exit=$?"
make vnc VERSION=7.6.7 ARCH=mips64le ; echo "exit=$?"
```
Expected: 两次都打印 `build.sh: FLAVOR=vnc 只支持 amd64 与 arm64（得到 ARCH=...）`，`exit=1`

- [ ] **Step 5: 验证 vncless 支持 i386 与 mips64le**

```bash
make vncless VERSION=7.6.3 ARCH=i386
make vncless VERSION=7.6.3 ARCH=mips64le
```
Expected: 退出码 0（`build-args/ec/7.6.3.env` 里有 `VPN_URL_I386` 与 `VPN_URL_MIPS64LE`）

- [ ] **Step 6: 验证 arm64 交叉构建（qemu）能装上 aarch64 的 selkies**

```bash
docker run --privileged --rm tonistiigi/binfmt --install arm64
make vnc VERSION=7.6.7 ARCH=arm64
```
Expected: 退出码 0；构建日志里 selkies 阶段下载的是 `selkies-2.3.1-arm64.deb`

- [ ] **Step 7: 验证缓存复用**

```bash
make vnc VERSION=7.6.7 >/dev/null
time make vnc VERSION=7.6.7
```
Expected: 第二次构建显著更快，日志里 `apt-base`/`apt-gui` 等阶段显示 `CACHED`

- [ ] **Step 8: 清理**

```bash
docker image rm easyconnect:7.6.7 easyconnect:vncless-7.6.7 easyconnect:cli atrust 2>/dev/null || true
git status --short
```
Expected: 工作区干净（本任务不产生改动，无需提交）

---

## 附：提交顺序

Task 1 → Task 10 各自一个 commit，共 10 个。若中途需要回退，按 Task 逆序 `git revert` 即可，每个 Task 都是自洽的。