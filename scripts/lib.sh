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

# release_tag：release（tag）构建时返回 tag 名（如 v0.0.1），否则为空。
# 用于给镜像加带 release 版本后缀的固定 tag，避免再次发布时覆盖旧版本。
release_tag() {
	if [ "${GITHUB_REF_TYPE:-}" = tag ]; then
		printf '%s' "${GITHUB_REF_NAME:-}"
	fi
}

# branch_prefix：master 为空（tag 不带前缀），develop 用 dev，其余用分支名。
# release 构建时 actions/checkout 落在 tag 上，是 detached HEAD，若不先判断就会回落到短 commit
# id，把镜像 tag 变成 c837a62-7.6.7 这种，所以 tag 构建直接返回空。
# CI 里其他 detached HEAD 场景仍用短 commit id，否则 tag 会退化成 latest。
branch_prefix() {
	local prefix
	if [ "${GITHUB_REF_TYPE:-}" = tag ]; then
		printf ''
		return
	fi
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
		# ghcr 要求全小写，仓库改名成混合大小写时这里不转就会 invalid reference format
		local cache_ref
		cache_ref="$( printf %s "$CACHE_REF" | tr '[:upper:]' '[:lower:]' )"
		args+=(--cache-from "type=registry,ref=$cache_ref" \
		       --cache-to "type=registry,ref=$cache_ref,mode=max")
	fi
	docker buildx build "${args[@]}" "${BUILD_ARGS[@]}" "$@" -f Dockerfile .
}
