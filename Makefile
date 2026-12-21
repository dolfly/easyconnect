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
