#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

ARCH_MODE="amd64"
VERSION="0.11.0"
IMAGE_NAME="genoffice-mcp"
TAG=""
FROM_SOURCE=0
USE_CN_MIRROR=1
NODE_IMAGE=""
DEBIAN_IMAGE=""
DEB_PATH=""
DEB_URL=""
DEB_SHA256=""
NO_CACHE=0
PUSH=0

usage() {
  cat <<'EOF'
用法:
  ./deploy/k8s-mcp/build.sh [选项]

选项:
  -a, --arch <mode>           目标架构（默认: amd64）
                                amd64  | linux/amd64 | x86_64  -> 构建 linux/amd64 镜像
                                arm64  | linux/arm64 | aarch64 -> 构建 linux/arm64 镜像
                                native | host | local          -> 自动匹配当前机器架构（Apple Silicon 为 linux/arm64）
  -t, --tag <image:tag>       自定义镜像名与标签（默认: genoffice-mcp:<version|local>-<arch>）
  -v, --version <ver>         Release 版本号（仅 Release deb 模式生效，默认: 0.11.0）
  --from-source               强制从当前仓库源码在 Docker 内多阶段编译（arm64 未传 --deb 时自动启用）
  --no-cn-mirror              关闭国内镜像源（默认开启清华 APT & Rust / npmmirror）
  --node-image <image>        自定义 builder 基础镜像（如 docker.m.daocloud.io/library/node:22-bookworm-slim）
  --debian-image <image>      自定义运行时基础镜像（如 docker.m.daocloud.io/library/debian:bookworm-slim）
  --deb <path>                可选：使用已有本地 .deb 文件跳过源码编译
  --deb-url <url>             可选：自定义 .deb 下载地址
  --deb-sha256 <sha256>       可选：指定 .deb 的 SHA256 校验值（传空串 "" 可跳过校验）
  --no-cache                  构建时禁用 Docker 缓存
  --push                      构建完成后直接推送镜像（使用 buildx --push）
  -h, --help                  显示此帮助信息

示例:
  # 1. 一键构建匹配当前机器的镜像（默认走国内源，Apple Silicon Mac -> linux/arm64）
  ./deploy/k8s-mcp/build.sh --arch native

  # 2. 一键构建 linux/amd64 镜像
  ./deploy/k8s-mcp/build.sh --arch amd64

  # 3. 若 Docker Hub 拉基础镜像也慢，可指定国内 Docker 镜像前缀
  ./deploy/k8s-mcp/build.sh --arch native \
    --node-image docker.m.daocloud.io/library/node:22-bookworm-slim \
    --debian-image docker.m.daocloud.io/library/debian:bookworm-slim
EOF
}

detect_host_arch() {
  local m
  m="$(uname -m)"
  case "$m" in
    x86_64|amd64)
      echo "amd64"
      ;;
    arm64|aarch64)
      echo "arm64"
      ;;
    *)
      echo "不支持的宿主机架构: $m" >&2
      exit 1
      ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -a|--arch)
      [[ $# -lt 2 ]] && { echo "错误: $1 需要一个参数" >&2; exit 1; }
      ARCH_MODE="$2"
      shift 2
      ;;
    -t|--tag)
      [[ $# -lt 2 ]] && { echo "错误: $1 需要一个参数" >&2; exit 1; }
      TAG="$2"
      shift 2
      ;;
    -v|--version)
      [[ $# -lt 2 ]] && { echo "错误: $1 需要一个参数" >&2; exit 1; }
      VERSION="$2"
      shift 2
      ;;
    --from-source)
      FROM_SOURCE=1
      shift
      ;;
    --cn-mirror)
      USE_CN_MIRROR=1
      shift
      ;;
    --no-cn-mirror)
      USE_CN_MIRROR=0
      shift
      ;;
    --node-image)
      [[ $# -lt 2 ]] && { echo "错误: $1 需要一个参数" >&2; exit 1; }
      NODE_IMAGE="$2"
      shift 2
      ;;
    --debian-image)
      [[ $# -lt 2 ]] && { echo "错误: $1 需要一个参数" >&2; exit 1; }
      DEBIAN_IMAGE="$2"
      shift 2
      ;;
    --deb)
      [[ $# -lt 2 ]] && { echo "错误: $1 需要一个参数" >&2; exit 1; }
      DEB_PATH="$2"
      shift 2
      ;;
    --deb-url)
      [[ $# -lt 2 ]] && { echo "错误: $1 需要一个参数" >&2; exit 1; }
      DEB_URL="$2"
      shift 2
      ;;
    --deb-sha256)
      [[ $# -lt 2 ]] && { echo "错误: $1 需要一个参数" >&2; exit 1; }
      DEB_SHA256="$2"
      shift 2
      ;;
    --no-cache)
      NO_CACHE=1
      shift
      ;;
    --push)
      PUSH=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$ARCH_MODE" in
  amd64|linux/amd64|x86_64)
    TARGET_ARCH="amd64"
    ;;
  arm64|linux/arm64|aarch64)
    TARGET_ARCH="arm64"
    ;;
  native|host|local)
    TARGET_ARCH="$(detect_host_arch)"
    ;;
  *)
    echo "错误: 不支持的 --arch 值 '$ARCH_MODE'（可选: amd64, arm64, native）" >&2
    exit 1
    ;;
esac

PLATFORM="linux/${TARGET_ARCH}"

# arm64 官方无预编译 deb：未指定 --deb / --deb-url 时自动切到多阶段源码构建
if [[ "$TARGET_ARCH" == "arm64" && -z "$DEB_PATH" && -z "$DEB_URL" ]]; then
  FROM_SOURCE=1
fi

if [[ -z "$TAG" ]]; then
  if [[ "$FROM_SOURCE" == "1" ]]; then
    TAG="${IMAGE_NAME}:local-${TARGET_ARCH}"
  else
    TAG="${IMAGE_NAME}:${VERSION}-${TARGET_ARCH}"
  fi
fi

STAGED_DEB=""
cleanup() {
  if [[ -n "$STAGED_DEB" && -f "$STAGED_DEB" ]]; then
    rm -f "$STAGED_DEB"
  fi
}
trap cleanup EXIT

EXTRA_FLAGS=()
if [[ "$NO_CACHE" == "1" ]]; then
  EXTRA_FLAGS+=(--no-cache)
fi

BUILD_ARGS=(
  --build-arg "USE_CN_MIRROR=${USE_CN_MIRROR}"
)
[[ -n "$NODE_IMAGE" ]]   && BUILD_ARGS+=(--build-arg "NODE_IMAGE=${NODE_IMAGE}")
[[ -n "$DEBIAN_IMAGE" ]] && BUILD_ARGS+=(--build-arg "DEBIAN_IMAGE=${DEBIAN_IMAGE}")

if [[ "$FROM_SOURCE" == "1" ]]; then
  DOCKERFILE="${SCRIPT_DIR}/Dockerfile.source"
  CONTEXT="${REPO_ROOT}"
  MODE_DESC="源码多阶段编译 (${DOCKERFILE})"
else
  DOCKERFILE="${SCRIPT_DIR}/Dockerfile"
  CONTEXT="${SCRIPT_DIR}"
  MODE_DESC="预编译 deb 打包 (${DOCKERFILE})"
  BUILD_ARGS+=(--build-arg "GENOFFICE_VERSION=${VERSION}")

  if [[ -n "$DEB_PATH" ]]; then
    if [[ ! -f "$DEB_PATH" ]]; then
      echo "错误: 找不到指定的 .deb 文件: $DEB_PATH" >&2
      exit 1
    fi
    STAGED_NAME=".tmp-genoffice-${TARGET_ARCH}.deb"
    STAGED_DEB="${SCRIPT_DIR}/${STAGED_NAME}"
    cp "$DEB_PATH" "$STAGED_DEB"
    BUILD_ARGS+=(--build-arg "LOCAL_DEB=${STAGED_NAME}")
  fi

  if [[ -n "$DEB_URL" ]]; then
    BUILD_ARGS+=(--build-arg "GENOFFICE_DEB_URL=${DEB_URL}")
    if [[ -z "$DEB_SHA256" ]]; then
      BUILD_ARGS+=(--build-arg "GENOFFICE_DEB_SHA256=")
    fi
  fi

  if [[ -n "$DEB_SHA256" ]]; then
    BUILD_ARGS+=(--build-arg "GENOFFICE_DEB_SHA256=${DEB_SHA256}")
  fi
fi

echo "==> 目标平台: ${PLATFORM}"
echo "==> 构建模式: ${MODE_DESC}"
echo "==> 国内镜像: $([[ "$USE_CN_MIRROR" == "1" ]] && echo "开启 (清华 APT & Rust / npmmirror)" || echo "关闭")"
echo "==> 镜像标签: ${TAG}"
[[ -n "$DEB_PATH" ]] && echo "==> 本地 deb: ${DEB_PATH}"
[[ -n "$DEB_URL" ]]  && echo "==> 远程 deb: ${DEB_URL}"

if [[ "$PUSH" == "1" ]]; then
  DOCKER_BUILDKIT=1 docker buildx build \
    --platform "${PLATFORM}" \
    -f "${DOCKERFILE}" \
    -t "${TAG}" \
    ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} \
    ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} \
    --push \
    "${CONTEXT}"
else
  DOCKER_BUILDKIT=1 docker build \
    --platform "${PLATFORM}" \
    -f "${DOCKERFILE}" \
    -t "${TAG}" \
    ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} \
    ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} \
    "${CONTEXT}"
fi

echo "==> 构建完成: ${TAG} (${PLATFORM})"
