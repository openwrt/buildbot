ARG APK_TOOLS_VERSION=3.0.10_git20261208

FROM alpinelinux/build-base:latest-x86_64 AS apk-builder

RUN abuild-apk add -u \
	gcc \
	linux-headers \
	lua5.3-dev \
	lua5.3-lzlib \
	meson \
	musl-dev \
	ninja \
	openssl-dev \
	openssl-libs-static \
	patch \
	zlib-dev \
	zlib-static \
	zstd \
	zstd-dev \
	zstd-static

ARG APK_TOOLS_VERSION
ARG APK_TOOLS_SHA256=2c87d8a5216ed6b1c3f896b51c1c95a6d8893e0455d4dcc53e0b8e2b67a9855d
ARG APK_TOOLS_URL=https://sources.openwrt.org/apk-${APK_TOOLS_VERSION}.tar.zst

WORKDIR /tmp
RUN wget -O apk-tools.tar.zst "$APK_TOOLS_URL"
RUN echo "$APK_TOOLS_SHA256  apk-tools.tar.zst" | sha256sum -c - && \
	tar --zstd -xf apk-tools.tar.zst

WORKDIR /tmp/apk-${APK_TOOLS_VERSION}
COPY docker/buildmaster/patches /tmp/apk-patches
RUN for p in /tmp/apk-patches/*.patch; do patch -p1 < "$p" || exit 1; done
RUN VERSION=${APK_TOOLS_VERSION} meson setup build \
		--buildtype=release \
		-Db_lto=true \
		-Ddefault_library=static \
		-Dc_link_args=-static \
		-Dprefer_static=true \
		-Dcrypto_backend=openssl \
		-Durl_backend=libfetch \
		-Dhelp=enabled \
		-Dlua_version=5.3 \
		-Dlua=disabled \
		-Dpython=disabled \
		-Ddocs=disabled \
		-Dtests=disabled \
		-Dzstd=enabled && \
	meson compile -C build


FROM rust:1-alpine AS signer-builder

ARG OPENWRT_SIGNER_REV=83b0d64387eaeacbc3794cdc24281a8c450f4096
ARG OPENWRT_SIGNER_SHA256=6182754b2a09fe7fe7eaa55f575a1be290dc3205e7897286e7d9059103720d28
ARG OPENWRT_SIGNER_URL=https://github.com/ynezz/openwrt-signer/archive/${OPENWRT_SIGNER_REV}.tar.gz

RUN apk add --no-cache musl-dev

WORKDIR /src/signer
RUN wget -O openwrt-signer.tar.gz "$OPENWRT_SIGNER_URL" && \
	echo "$OPENWRT_SIGNER_SHA256  openwrt-signer.tar.gz" | sha256sum -c - && \
	tar -xzf openwrt-signer.tar.gz --strip-components=1 && \
	rm -f openwrt-signer.tar.gz

ENV OPENWRT_SIGNER_GIT_SHA=${OPENWRT_SIGNER_REV}
ENV RUSTFLAGS="-C target-feature=+crt-static"
RUN cargo build --release --locked


FROM        debian:13
LABEL       maintainer="OpenWrt Maintainers"

ARG         DEBIAN_FRONTEND=noninteractive
ARG         BUILDBOT_VERSION=4.3.0
ARG         BUILDBOT_CONFIG_SHA=unknown
ARG         APK_TOOLS_VERSION

ENV         BUILDMASTER_CONFIG=config.ini
ENV         BUILDMASTER_PHASE=1

USER root

RUN \
	apt-get update && \
	apt-get install -y \
		build-essential \
		gawk \
		git-core \
		gnupg \
		gosu \
		libncurses-dev \
		locales \
		pv \
		pwgen \
		python3-venv \
		python3-pip \
		signify-openbsd \
		wget && \
	apt-get clean && \
	localedef -i en_US -c -f UTF-8 -A /usr/share/locale/locale.alias en_US.UTF-8

RUN python3 -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"
RUN pip3 install -U pip
RUN \
	pip3 install \
		"buildbot==$BUILDBOT_VERSION" \
		"buildbot-www==$BUILDBOT_VERSION" \
		"buildbot-waterfall-view==$BUILDBOT_VERSION" \
		"buildbot-console-view==$BUILDBOT_VERSION" \
		"buildbot-grid-view==$BUILDBOT_VERSION" \
		"buildbot-worker==$BUILDBOT_VERSION" \
		pyOpenSSL \
		service_identity

# Brand the home page of the React UI and link the config revision. The
# bundle is minified, so match the JSX runtime name instead of hardcoding it,
# and fail the build when the pattern no longer matches. Buildbot 4.3 emits
# h.jsx("h2",...), 4.4 emits (0,Y.jsx)(`h2`,...).
RUN \
	bundle="$(echo /opt/venv/lib/python*/site-packages/buildbot_www/static/assets/index-*.js)" && \
	sed -i -E \
	"s;(\(0,)?([A-Za-z_\$][A-Za-z0-9_\$]*)\.jsx\)?\([\"\`]h2[\"\`],\{children:[\"\`]Welcome to buildbot[\"\`]\}\);\2.jsxs(\2.Fragment,{children:[\2.jsx(\"h2\",{children:\"Welcome to OpenWrt buildbot\"}),\2.jsxs(\"p\",{children:[\"OpenWrt buildbot config: \",\2.jsx(\"a\",{href:\"https://git.openwrt.org/$BUILDBOT_CONFIG_SHA\",children:\"$BUILDBOT_CONFIG_SHA\"})]})]});" \
	"$bundle" && \
	grep -q "OpenWrt buildbot config: " "$bundle"

ENV LANG=en_US.utf8

COPY docker/buildmaster/files/entry.sh /entry.sh
COPY docker/buildmaster/files/start.sh /start.sh
COPY phase1 /phase1
COPY phase2 /phase2
COPY scripts /scripts
COPY --from=apk-builder /tmp/apk-${APK_TOOLS_VERSION}/build/src/apk /usr/bin/apk
COPY --from=signer-builder /src/signer/target/release/openwrt-signer /usr/local/bin/openwrt-signer

RUN \
    chmod 0755 /usr/local/bin/openwrt-signer && \
    ln -s /usr/local/bin/openwrt-signer /usr/local/bin/openwrt-apk-signer && \
    groupadd buildbot && \
    useradd \
	--create-home --home-dir /master \
	--comment "OpenWrt buildbot" \
	--gid buildbot --shell /bin/bash buildbot && \
    chown buildbot:buildbot /master && \
    chmod 0755 /entry.sh /start.sh

RUN \
	mkdir -p /home/buildbot && \
	chmod u=rwx,go= /home/buildbot && \
	chown --recursive buildbot:buildbot /home/buildbot && \
	gosu buildbot sh -c "gpg --homedir /home/buildbot/.gnupg --recv-keys 0x1D53D1877742E911"

VOLUME [ "/master" ]
ENTRYPOINT [ "/entry.sh" ]
CMD [ "start" ]
