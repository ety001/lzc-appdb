#!/usr/bin/env bash
set -euo pipefail

# 该脚本不适用于放入 lzc-build.yml 中
# 因为 lzc-cli project build 运行后, 最终的 manifest.yml 就不会再被修改

APPDIR="$(cd "$(dirname "$0")" && pwd)"
cd "$APPDIR"

DOCKER_BUILDER="${DOCKER_BUILDER:-ssd}"
DOCKERHUB_REPO="${DOCKERHUB_REPO:-ety001/rclone-ng}"

# 生成随机 tag（16位十六进制字符串）
RANDOM_TAG=$(openssl rand -hex 8)
echo "生成的随机 tag: $RANDOM_TAG"

BUILD_ARGS=()
if [ -n "${HTTPS_PROXY:-}" ]; then
    BUILD_ARGS+=(--build-arg "HTTPS_PROXY=${HTTPS_PROXY}")
fi
if [ -n "${HTTP_PROXY:-}" ]; then
    BUILD_ARGS+=(--build-arg "HTTP_PROXY=${HTTP_PROXY}")
fi
if [ -n "${RCLONE_VERSION:-}" ]; then
    BUILD_ARGS+=(--build-arg "RCLONE_VERSION=${RCLONE_VERSION}")
fi

# 使用 buildx 构建并推送 amd64 镜像到 Docker Hub
docker buildx build \
    --builder "$DOCKER_BUILDER" \
    --platform linux/amd64 \
    --push \
    "${BUILD_ARGS[@]}" \
    -t "${DOCKERHUB_REPO}:${RANDOM_TAG}" \
    -t "${DOCKERHUB_REPO}:latest" \
    ./docker

echo "开始复制镜像到懒猫官方源..."

# 执行 copy-image 命令并实时输出（避免登录提示或进度被吞掉）
TMP_OUT=$(mktemp)
trap 'rm -f "$TMP_OUT"' EXIT
lzc-cli appstore copy-image "${DOCKERHUB_REPO}:${RANDOM_TAG}" 2>&1 | tee "$TMP_OUT"
OUTPUT=$(cat "$TMP_OUT")

# 从输出中提取完整镜像地址（格式：uploaded: registry.lazycat.cloud/ety001/ety001/rclone-ng:HASH）
NEW_IMAGE=$(echo "$OUTPUT" | grep -oE 'registry\.lazycat\.cloud/[^[:space:]]+' | tail -n 1)

if [ -z "$NEW_IMAGE" ]; then
    echo "错误: 无法从输出中提取懒猫镜像地址"
    echo "输出: $OUTPUT"
    exit 1
fi

echo "提取的镜像地址: $NEW_IMAGE"

# 更新 lzc-manifest.yml 中的镜像地址
sed -i "s|image: registry\.lazycat\.cloud/[^[:space:]#]*|image: ${NEW_IMAGE}|g" lzc-manifest.yml

# 确保文件写入完成并刷新文件系统缓存
sync

# 验证更新是否成功
if grep -q "image: ${NEW_IMAGE}" lzc-manifest.yml; then
    echo "✓ 已更新 lzc-manifest.yml 中的镜像为: ${NEW_IMAGE}"
    echo "验证文件内容:"
    grep "image:" lzc-manifest.yml
else
    echo "✗ 错误: 更新 lzc-manifest.yml 失败"
    echo "当前文件内容:"
    grep "image:" lzc-manifest.yml
    exit 1
fi

echo "清理已有安装包..."
rm -f ./*.lpk
