#!/usr/bin/env bash
# wherdr 懒猫微服 LPK 构建与镜像同步脚本
#
# 用法：
#   ./build.sh image   # 构建并推送镜像到 Docker Hub（可通过 PLATFORMS / BUILDX_BUILDER 覆盖）
#   ./build.sh copy    # 通过 lzc-cli appstore copy-image 同步到懒猫官方源并回写 lzc-manifest.yml
#   ./build.sh lpk     # 构建 .lpk 安装包（不提交到 Git）
set -euo pipefail

APPDIR="$(cd "$(dirname "$0")" && pwd)"
DOCKERHUB_USER="${DOCKERHUB_USER:-ety001}"
WHERDR_VERSION="${WHERDR_VERSION:-98d88e9343246846adbc2ab93ab398ad7e0ac560}"
HC_VERSION="${HC_VERSION:-0.1.23}"
IMAGE_TAG="${IMAGE_TAG:-3.2.5-dev.98d88e9-hc${HC_VERSION}}"
IMAGE_REF="${DOCKERHUB_USER}/wherdr:${IMAGE_TAG}"
PLATFORMS="${PLATFORMS:-linux/amd64}"
BUILDX_BUILDER="${BUILDX_BUILDER:-}"

build_image() {
  local args=(
    buildx build
    --platform "${PLATFORMS}"
    --build-arg "WHERDR_VERSION=${WHERDR_VERSION}"
    --build-arg "HC_VERSION=${HC_VERSION}"
    -t "${IMAGE_REF}"
    --push
  )
  if [[ -n "${BUILDX_BUILDER}" ]]; then
    args+=(--builder "${BUILDX_BUILDER}")
  fi
  echo "构建并推送 ${IMAGE_REF} (${PLATFORMS}) ..."
  docker "${args[@]}" "${APPDIR}/docker"
}

copy_image() {
  local copied
  echo "同步 ${IMAGE_REF} 到懒猫 registry ..."
  copied="$(lzc-cli appstore copy-image "${IMAGE_REF}" | grep -oE 'registry\.lazycat\.cloud/[A-Za-z0-9._/@:-]+' | tail -n 1)"
  if [[ -z "${copied}" ]]; then
    echo "错误: 未能从 lzc-cli 输出中提取 registry.lazycat.cloud 镜像地址" >&2
    exit 1
  fi
  sed -i -E "s|^([[:space:]]*image:[[:space:]]*).*|\1${copied}|" "${APPDIR}/lzc-manifest.yml"
  echo "lzc-manifest.yml 已更新为: ${copied}"
}

build_lpk() {
  cd "${APPDIR}"
  rm -f ./*.lpk
  lzc-cli project build
}

case "${1:-lpk}" in
  image) build_image ;;
  copy)  copy_image ;;
  lpk)   build_lpk ;;
  *)
    echo "用法: $0 {image|copy|lpk}" >&2
    exit 1
    ;;
esac
