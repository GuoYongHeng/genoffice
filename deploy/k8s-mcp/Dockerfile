# 基于官方 Release .deb 或本地 .deb 构建全功能 MCP 服务镜像（含 Electron + Xvfb 渲染能力）
# 推荐使用配套脚本构建：
#   ./deploy/k8s-mcp/build.sh --arch amd64
#   ./deploy/k8s-mcp/build.sh --arch native

ARG DEBIAN_IMAGE=debian:bookworm-slim
FROM ${DEBIAN_IMAGE}

ARG TARGETARCH
ARG USE_CN_MIRROR=1
ARG GENOFFICE_VERSION=0.11.0
ARG GENOFFICE_DEB_SHA256=a59241bd30dcee12314990f7d438ec2bc4a5e93c5c1c242b203361529dc44c29
ARG GENOFFICE_DEB_URL=""
ARG LOCAL_DEB=""

# 1. 切换 Debian 国内源，安装 GenOffice deb 及运行依赖（Xvfb / 字体 / Chromium 缺失库）
RUN --mount=type=bind,source=.,target=/ctx \
  set -eu; \
  if [ "${USE_CN_MIRROR}" = "1" ]; then \
    sed -i 's|deb.debian.org|mirrors.tuna.tsinghua.edu.cn|g; s|security.debian.org|mirrors.tuna.tsinghua.edu.cn|g' \
      /etc/apt/sources.list.d/debian.sources 2>/dev/null || true; \
    sed -i 's|deb.debian.org|mirrors.tuna.tsinghua.edu.cn|g; s|security.debian.org|mirrors.tuna.tsinghua.edu.cn|g' \
      /etc/apt/sources.list 2>/dev/null || true; \
  fi; \
  apt-get update; \
  if [ -n "${LOCAL_DEB}" ]; then \
    cp "/ctx/${LOCAL_DEB}" /tmp/genoffice.deb; \
  else \
    apt-get install -y --no-install-recommends curl ca-certificates; \
    DEB_URL="${GENOFFICE_DEB_URL:-https://github.com/genspark-ai/genoffice/releases/download/v${GENOFFICE_VERSION}/genoffice_${GENOFFICE_VERSION}_${TARGETARCH}.deb}"; \
    curl -fsSL -o /tmp/genoffice.deb "${DEB_URL}"; \
    if [ -n "${GENOFFICE_DEB_SHA256}" ]; then \
      echo "${GENOFFICE_DEB_SHA256}  /tmp/genoffice.deb" | sha256sum -c -; \
    fi; \
  fi; \
  apt-get install -y --no-install-recommends \
    /tmp/genoffice.deb \
    xvfb \
    fonts-noto-cjk \
    fonts-noto-core \
    fonts-noto-color-emoji \
    libgbm1 \
    libasound2 \
    libxkbcommon0; \
  rm -f /tmp/genoffice.deb; \
  apt-get purge -y curl 2>/dev/null || true; \
  apt-get autoremove -y; \
  rm -rf /var/lib/apt/lists/*

# 2. 禁用应用内自动更新
RUN rm -f /opt/GenOffice/resources/app-update.yml

# 3. 非 root 用户运行
RUN useradd -u 1000 -m genoffice

COPY --chmod=755 genoffice-electron-wrap /usr/local/bin/genoffice-electron-wrap
COPY --chmod=755 mcp-entrypoint.sh /usr/local/bin/mcp-entrypoint.sh

USER genoffice

ENV GENOFFICE_APP_BIN=/usr/local/bin/genoffice-electron-wrap \
    GENOFFICE_MCP_PORT=3000 \
    GENOFFICE_MCP_HOST=0.0.0.0 \
    GENOFFICE_TRUST_PROXY_HEADERS=1 \
    GENOFFICE_AUDIT_LOG=off

EXPOSE 3000

ENTRYPOINT ["/usr/local/bin/mcp-entrypoint.sh"]
