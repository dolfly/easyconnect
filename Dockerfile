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

# 必须一行一个目录：COPY 多个源目录时拷的是各自的「内容」并平铺到目标目录，
# 写成 COPY fake-hwaddr fake-getlogin /tmp/src/ 会让 /tmp/src/fake-hwaddr 不存在。
COPY fake-hwaddr /tmp/src/fake-hwaddr
COPY fake-getlogin /tmp/src/fake-getlogin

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
        case "$ver" in \
            7.6.3) url="${EC_763_URL}" ;; \
            7.6.7) url="${EC_767_URL}" ;; \
        esac && \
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