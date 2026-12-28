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

# 官方 debian 镜像没有 mips64le（bookworm/bullseye/trixie 都没有），这个架构构建不出来
if [ local != "$ARCH" ] && [ mips64le = "$ARCH" ]; then
	echo "build.sh: 官方 debian 镜像没有 mips64le，该架构不支持" >&2
	exit 1
fi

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
