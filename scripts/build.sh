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

env_file="build-args/${PRODUCT}/${VERSION}.env"
[ -f "$env_file" ] || { echo "build.sh: 找不到 $env_file" >&2; exit 1; }

# 分支前缀：master 无前缀，develop 用 dev，其余用分支名
prefix="$(git branch --show-current)"
case "$prefix" in
	master) prefix= ;;
	develop) prefix=dev ;;
esac

# FLAVOR → stage target 与 tag 片段
tag_parts=()
case "$FLAVOR" in
	vnc)
		case "$PRODUCT" in
			ec) target=ec-vnc ;;
			*)  target=trust-vnc ;;
		esac
		tag_parts=("$VERSION") ;;
	vncless)
		target=vncless
		tag_parts=(vncless "$VERSION") ;;
	cli)
		target=cli
		tag_parts=(cli) ;;
	*)
		echo "build.sh: 未知 FLAVOR=$FLAVOR（可选 vnc/vncless/cli）" >&2
		exit 1 ;;
esac

[ -n "$IMAGE" ] || IMAGE="$(image_name "$PRODUCT"):$(to_tag "$prefix" "${tag_parts[@]}")"
[ -n "$TAG" ] && IMAGE="$(image_name "$PRODUCT"):$TAG"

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

out=(--load)
if [ 1 = "$PUSH" ]; then out=(--push); fi

load_build_args "$env_file"
echo "build.sh: target=$target image=$IMAGE platform=$platform" >&2
docker_buildx "$target" "$IMAGE" "$platform" "${out[@]}"
