#!/usr/bin/env bash
# 全矩阵构建：每个 (产品, 版本, 变体) 一次多平台 buildx build。
# PUSH=1 直推 manifest list；PUSH=0 仅本地加载（此时只允许单平台）。
# 某个镜像失败不会中止后续镜像：失败项收集起来，全部跑完后统一非零退出。
# 注意：中途失败的镜像不会回滚，已推的镜像与 buildcache 会留在 registry 里，重跑即可覆盖。
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=lib.sh
. scripts/lib.sh

: "${PUSH:=1}"
: "${VNC_PLATFORMS:=linux/amd64,linux/arm64}"
# 官方 debian 镜像没有 mips64le，只能出这三个架构
: "${EC_ALL_PLATFORMS:=linux/amd64,linux/arm64,linux/i386}"
# aTrust 有 amd64/arm64 的包
: "${ATRUST_PLATFORMS:=linux/amd64,linux/arm64}"

prefix="$(branch_prefix)"
release="$(release_tag)"
failed=()

# pinned <tag 词...>：release 构建时输出「词-release」作为固定 tag（如 7.6.7-v0.0.1），
# 否则输出空串。固定 tag 让每个 release 的镜像不会被后续发布覆盖。
pinned() {
	[ -n "$release" ] && [ "$#" -gt 0 ] || return 0
	to_tag "$@" "$release"
}

# one <image> <target> <platform> <env_file|-> <pinned_tag|-> <tag 词...>
# 浮动 tag 由 tag 词拼出；pinned_tag 非空时同一次 buildx 额外多打一个固定 tag
one() {
	local image="$1" target="$2" platform="$3" env_file="$4" pinned="$5"
	shift 5
	local tag
	tag="$(to_tag "$@")"
	if [ 1 != "$PUSH" ] && [ "${platform#*,}" != "$platform" ]; then
		echo "build-all: 多平台 $platform 需要 PUSH=1（--load 不支持多平台）" >&2
		failed+=("$image:$tag")
		return 0
	fi
	if [ - = "$env_file" ]; then
		BUILD_ARGS=()
	elif ! load_build_args "$env_file"; then
		failed+=("$image:$tag")
		return 0
	fi
	local out=(--load)
	if [ 1 = "$PUSH" ]; then out=(--push); fi
	local extra=()
	if [ -n "$pinned" ]; then
		extra=(-t "$image:$pinned")
	fi
	if ! docker_buildx "$target" "${image}:$tag" "$platform" "${out[@]}" "${extra[@]}"; then
		echo "build-all: 构建失败 $image:$tag" >&2
		failed+=("$image:$tag")
	fi
}

ec_image="$(ec_image_name)"
atrust_image="$(atrust_image_name)"
etrust_image="$(etrust_image_name)"

# --- EasyConnect：vnc 只发 amd64/arm64，vncless 发全部三个架构
for ver in 7.6.3 7.6.7; do
	one "$ec_image" ec-vnc "$VNC_PLATFORMS" "build-args/ec/${ver}.env" "$(pinned "$ver")" "$prefix" "$ver"
	one "$ec_image" vncless "$EC_ALL_PLATFORMS" "build-args/ec/${ver}.env" "$(pinned vncless "$ver")" "$prefix" vncless "$ver"
done
# 7.6.7 同时是 latest（只有浮动 tag，固定 tag 已由上面的 7.6.7 给出）
one "$ec_image" ec-vnc "$VNC_PLATFORMS" "build-args/ec/7.6.7.env" "" "$prefix"
one "$ec_image" vncless "$EC_ALL_PLATFORMS" "build-args/ec/7.6.7.env" "" "$prefix" vncless
one "$ec_image" cli linux/amd64 - "$(pinned cli)" "$prefix" cli

# --- aTrust / eTrust：浮动 tag 不带版本号，release 构建时固定 tag 带上软件版本
one "$atrust_image" trust-vnc "$VNC_PLATFORMS" "build-args/atrust/2.5.16.20.env" "$(pinned 2.5.16.20)" "$prefix"
one "$atrust_image" vncless "$ATRUST_PLATFORMS" "build-args/atrust/2.5.16.20.env" "$(pinned vncless 2.5.16.20)" "$prefix" vncless
one "$etrust_image" trust-vnc linux/amd64 "build-args/etrust/1.1.13.13_10782.env" "$(pinned 1.1.13.13_10782)" "$prefix"
one "$etrust_image" vncless linux/amd64 "build-args/etrust/1.1.13.13_10782.env" "$(pinned vncless 1.1.13.13_10782)" "$prefix" vncless

if [ "${#failed[@]}" -gt 0 ]; then
	echo "build-all: ${#failed[@]} 个镜像失败：" >&2
	printf '  - %s\n' "${failed[@]}" >&2
	exit 1
fi
