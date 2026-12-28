#!/bin/sh
# EC_HOST 没显式传时回落到 BuildKit 的 TARGETARCH。
# BuildKit 的架构名与 dpkg/交叉工具链不一致：32 位 x86 是 386（dpkg 叫 i386），
# mips64le（dpkg 叫 mips64el），这里统一成 dpkg 的名字再比较。
EC_HOST="${EC_HOST:-${TARGETARCH:-}}"
case "$EC_HOST" in
	386)      EC_HOST=i386 ;;
	mips64le) EC_HOST=mips64el ;;
esac
if [ -z "$EC_HOST" -o "$(dpkg --print-architecture)" = "$EC_HOST" ]; then
	ecgccpkg=build-essential
	ecprefix=
	ec_cc=gcc
	is_echost_foreign=
	is_echost_foreign() { false; }
else
	case "$EC_HOST" in
		i386 )
			ecqemu=qemu-i386
			ecgccpkg=crossbuild-essential-i386
			ecprefix=i386-linux-gnu ;;
		amd64 )
			ecqemu=qemu-x86_64
			ecgccpkg=crossbuild-essential-amd64
			ecprefix=x86_64-linux-gnu ;;
		armhf )
			ecqemu=qemu-arm
			ecgccpkg=crossbuild-essential-armhf
			ecprefix=arm-linux-gnueabihf ;;
		arm64 )
			ecqemu=qemu-aarch64
			ecgccpkg=crossbuild-essential-arm64
			ecprefix=aarch64-linux-gnu ;;
		mips64el )
			ecqemu=qemu-mips64el
			ecgccpkg=crossbuild-essential-mips64el
			ecprefix=mips64el-linux-gnuabi64 ;;
		* )
			echo "Unsupported platform ${EC_HOST}" >&2
			false ;;
	esac &&
	ec_cc=${ecprefix}-gcc &&
	is_echost_foreign=1 &&
	is_echost_foreign() { true; }
fi
