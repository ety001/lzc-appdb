#!/usr/bin/env bash
# Multica 懒猫微服 LPK 与本地 Runtime 常规升级工具
#
# 用法：
#   ./build.sh check [vX.Y.Z]                       # 预检最新稳定版或指定版本的 ghcr 镜像与 CLI 发行包
#   ./build.sh bump <X.Y.Z|vX.Y.Z>                  # 预检 + 归档旧 LPK + 更新版本号 + 构建新 LPK
#   ./build.sh lpk                                  # 归档顶层旧 LPK 并构建新 LPK
#   ./build.sh backup                               # 远端 PostgreSQL pg_dump 备份 + 解压非空校验
#   ./build.sh pull                                 # 预拉取 manifest 中 backend/web 镜像
#   ./build.sh params [--force]                     # 非破坏性检查/兜底写入部署参数
#   ./build.sh install                              # 上传 LPK + lpk-manager 原地升级（无 start 竞态）
#   ./build.sh upgrade-runtime [X.Y.Z|vX.Y.Z]       # 锁步升级本地 CLI（SHA256 校验 + 任务安全热重载）
#   ./build.sh verify                               # 容器健康、/readyz、HTTPS 入口、daemon 心跳验收
#   ./build.sh rollback <X.Y.Z|lpk路径> [--with-runtime] [--yes]
#                                                   # 应急回滚服务端 LPK（可选联动回退本地 CLI）
#
# 私有环境配置（如 LZC_SSH）请放在同目录 .env.local（参考 .env.local.example）或通过环境变量传入。
set -euo pipefail

APPDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ENV_OVERRIDE_KEYS=(
  LZC_SSH
  LZC_BACKUP_DIR
  MULTICA_APP_URL
  MULTICA_SERVER_URL
  MULTICA_CLI_BIN
  MULTICA_DAEMON_LOG
  MULTICA_CONFIG
  MULTICA_HEALTH_WAIT_SECONDS
)
declare -A CALLER_ENV_OVERRIDES=()
for _k in "${ENV_OVERRIDE_KEYS[@]}"; do
  if [[ -n "${!_k:-}" ]]; then
    CALLER_ENV_OVERRIDES["$_k"]="${!_k}"
  fi
done

if [[ -f "$APPDIR/.env.local" ]]; then
  # shellcheck disable=SC1091
  source "$APPDIR/.env.local"
fi

# 命令行 / 外部环境变量优先级高于 .env.local
if (( ${#CALLER_ENV_OVERRIDES[@]} > 0 )); then
  for _k in "${!CALLER_ENV_OVERRIDES[@]}"; do
    printf -v "$_k" '%s' "${CALLER_ENV_OVERRIDES[$_k]}"
  done
fi
unset _k CALLER_ENV_OVERRIDES

PKG_ID="ink.akawa.ety001.multica"
CONTAINER_PREFIX="inkakawaety001multica"
GITHUB_REPO="multica-ai/multica"
GHCR_BACKEND_REPO="multica-ai/multica-backend"
GHCR_WEB_REPO="multica-ai/multica-web"
MANIFEST_ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"

LZC_SSH="${LZC_SSH:-}"
LZC_BACKUP_DIR="${LZC_BACKUP_DIR:-/lzcsys/data/multica-pg-backup}"
LZC_PARAMS_PATH="/lzcsys/data/system/pkgm/deploy.var/${PKG_ID}/deploy_params_value.json"
CLI_BIN="${MULTICA_CLI_BIN:-/usr/local/bin/multica}"
DAEMON_LOG="${MULTICA_DAEMON_LOG:-$HOME/.multica/daemon.log}"
MULTICA_CONFIG="${MULTICA_CONFIG:-$HOME/.multica/config.json}"
MULTICA_HEALTH_WAIT_SECONDS="${MULTICA_HEALTH_WAIT_SECONDS:-300}"
DAEMON_SERVICE_NAME="multica-daemon.service"

VER=""
TAG=""
CLEANUP_TMPDIR=""
CLEANUP_TMP_TARGET=""

cleanup_temp_artifacts() {
  if [[ -n "$CLEANUP_TMP_TARGET" && -e "$CLEANUP_TMP_TARGET" ]]; then
    rm -f -- "$CLEANUP_TMP_TARGET"
  fi
  if [[ -n "$CLEANUP_TMPDIR" && -d "$CLEANUP_TMPDIR" ]]; then
    rm -rf -- "$CLEANUP_TMPDIR"
  fi
}
trap cleanup_temp_artifacts EXIT

log() {
  printf '%s\n' "$*"
}

warn() {
  printf 'WARN: %s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少依赖命令: $1"
}

require_ssh() {
  [[ -n "$LZC_SSH" ]] || die "未配置 LZC_SSH，请在环境变量或 $APPDIR/.env.local 中设置（参考 .env.local.example）"
  require_cmd ssh
  require_cmd scp
}

ssh_lzc() {
  ssh -o BatchMode=yes -o ConnectTimeout=15 "$LZC_SSH" "$@"
}

normalize_version() {
  local raw="${1:-}"
  raw="${raw#v}"
  [[ -n "$raw" ]] || die "版本号不能为空"
  if [[ ! "$raw" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
    die "无效版本号格式: $1（期望 X.Y.Z 或 vX.Y.Z）"
  fi
  VER="$raw"
  TAG="v${VER}"
}

current_pkg_version() {
  local ver
  ver="$(awk -F':[[:space:]]*' '/^version:/{print $2; exit}' "$APPDIR/package.yml" | tr -d "\"'[:space:]")"
  [[ -n "$ver" ]] || die "无法从 $APPDIR/package.yml 读取 version"
  printf '%s\n' "$ver"
}

manifest_image() {
  local svc="$1"
  awk -v target="  ${svc}:" '
    $0 == target { in_svc = 1; next }
    in_svc && /^  [A-Za-z0-9_-]+:/ { in_svc = 0 }
    in_svc && /^[[:space:]]+image:/ {
      sub(/^[[:space:]]+image:[[:space:]]*/, "")
      gsub(/["'\''[:space:]]/, "")
      print
      exit
    }
  ' "$APPDIR/lzc-manifest.yml"
}

cli_arch() {
  case "$(uname -m)" in
    x86_64|amd64) printf 'amd64\n' ;;
    aarch64|arm64) printf 'arm64\n' ;;
    *) die "不支持的 CPU 架构: $(uname -m)" ;;
  esac
}

latest_release_tag() {
  local tag
  tag="$(curl -fsSL --connect-timeout 15 --max-time 60 "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || die "未能从 GitHub Releases 获取最新稳定版 tag"
  printf '%s\n' "$tag"
}

check_ghcr_manifest() {
  local repo="$1"
  local tag="$2"
  local token code
  token="$(curl -fsSL --connect-timeout 15 --max-time 60 "https://ghcr.io/token?scope=repository:${repo}:pull" | jq -r '.token // empty')"
  [[ -n "$token" ]] || die "获取 ghcr.io 匿名 pull token 失败: ${repo}"

  code="$(curl -sSL --connect-timeout 15 --max-time 60 -I -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: ${MANIFEST_ACCEPT}" \
    "https://ghcr.io/v2/${repo}/manifests/${tag}")"
  if [[ "$code" != "200" ]]; then
    die "ghcr 镜像不存在或不可访问: ghcr.io/${repo}:${tag} (HTTP ${code})"
  fi
  log "  [OK] ghcr.io/${repo}:${tag} (HTTP ${code})"
}

check_release() {
  require_cmd curl
  require_cmd jq

  local input="${1:-}"
  local cur_ver arch asset_name release_json has_cli has_sums
  cur_ver="$(current_pkg_version)"

  if [[ -z "$input" ]]; then
    input="$(latest_release_tag)"
  fi
  normalize_version "$input"

  log "当前 package.yml 版本: ${cur_ver}"
  log "目标检查版本: ${TAG}"

  check_ghcr_manifest "$GHCR_BACKEND_REPO" "$TAG"
  check_ghcr_manifest "$GHCR_WEB_REPO" "$TAG"

  arch="$(cli_arch)"
  asset_name="multica-cli-${VER}-linux-${arch}.tar.gz"
  release_json="$(curl -fsSL --connect-timeout 15 --max-time 60 "https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${TAG}")" || \
    die "GitHub Release 不存在: ${GITHUB_REPO}@${TAG}"

  has_cli="$(printf '%s' "$release_json" | jq -r --arg n "$asset_name" 'any(.assets[]?; .name == $n)')"
  has_sums="$(printf '%s' "$release_json" | jq -r 'any(.assets[]?; .name == "checksums.txt")')"

  [[ "$has_cli" == "true" ]] || die "GitHub Release ${TAG} 缺少资产: ${asset_name}"
  [[ "$has_sums" == "true" ]] || die "GitHub Release ${TAG} 缺少资产: checksums.txt"

  log "  [OK] GitHub Release ${TAG}: ${asset_name} + checksums.txt"
  if [[ "$cur_ver" == "$VER" ]]; then
    log "提示: package.yml 已处于 ${VER}"
  else
    log "预检通过: 可从 ${cur_ver} 升级至 ${VER}"
  fi
}

archive_top_lpks() {
  mkdir -p "$APPDIR/rollback"
  local -a lpks=()
  local f base
  shopt -s nullglob
  lpks=("$APPDIR"/*.lpk)
  shopt -u nullglob
  for f in "${lpks[@]}"; do
    base="$(basename "$f")"
    if [[ ! -e "$APPDIR/rollback/$base" ]]; then
      mv -- "$f" "$APPDIR/rollback/$base"
      log "已归档旧包: rollback/$base"
    else
      rm -f -- "$f"
      log "rollback/$base 已存在，移除顶层重复包: $base"
    fi
  done
}

build_lpk() {
  require_cmd lzc-cli
  archive_top_lpks
  (
    cd "$APPDIR"
    lzc-cli project build
  )
  local -a built=()
  shopt -s nullglob
  built=("$APPDIR"/"${PKG_ID}"-*.lpk)
  shopt -u nullglob
  [[ "${#built[@]}" -gt 0 ]] || die "未找到构建生成的 LPK 文件"
  log "构建完成: ${built[*]}"
}

bump_version() {
  local input="${1:-}"
  [[ -n "$input" ]] || die "用法: $0 bump <X.Y.Z|vX.Y.Z>"
  check_release "$input"

  archive_top_lpks

  local cur_ver
  cur_ver="$(current_pkg_version)"
  if [[ "$cur_ver" != "$VER" ]]; then
    sed -i -E "s|^version:[[:space:]]*.*$|version: ${VER}|" "$APPDIR/package.yml"
  fi

  sed -i -E \
    -e "s|(image:[[:space:]]*ghcr\\.io/${GHCR_BACKEND_REPO}:)[^[:space:]\"']+|\\1${TAG}|" \
    -e "s|(image:[[:space:]]*ghcr\\.io/${GHCR_WEB_REPO}:)[^[:space:]\"']+|\\1${TAG}|" \
    "$APPDIR/lzc-manifest.yml"

  # 复核替换结果，避免 manifest 结构变更导致静默漏改
  [[ "$(current_pkg_version)" == "$VER" ]] || die "package.yml 版本号更新失败"
  [[ "$(manifest_image backend)" == "ghcr.io/${GHCR_BACKEND_REPO}:${TAG}" ]] || die "lzc-manifest.yml backend 镜像更新失败"
  [[ "$(manifest_image web)" == "ghcr.io/${GHCR_WEB_REPO}:${TAG}" ]] || die "lzc-manifest.yml web 镜像更新失败"

  log "已更新 package.yml (${VER}) 与 lzc-manifest.yml (${TAG})"
  build_lpk
  log "下一步建议: 审阅 diff 并提交 PR；切流时依次执行 ./build.sh backup && ./build.sh pull && ./build.sh install && ./build.sh upgrade-runtime && ./build.sh verify"
}

backup_db() {
  require_ssh
  local cur_img cur_tag ts remote_file remote_cmd q_dir q_file q_pg
  cur_img="$(ssh_lzc "lzc-docker inspect --format '{{.Config.Image}}' ${CONTAINER_PREFIX}-backend-1 2>/dev/null || true")"
  cur_tag="${cur_img##*:}"
  if [[ -z "$cur_img" || "$cur_tag" == "$cur_img" || ! "$cur_tag" =~ ^[0-9A-Za-z._-]+$ ]]; then
    cur_tag="unknown"
  fi

  ts="$(date +%Y%m%d-%H%M%S)"
  remote_file="${LZC_BACKUP_DIR}/multica-${cur_tag}-${ts}.sql.gz"
  printf -v q_dir '%q' "$LZC_BACKUP_DIR"
  printf -v q_file '%q' "$remote_file"
  printf -v q_pg '%q' "${CONTAINER_PREFIX}-postgres-1"

  log "开始备份远端 PostgreSQL（当前后端版本标识: ${cur_tag}）..."
  remote_cmd="set -euo pipefail
mkdir -p ${q_dir}
tmp_file=${q_file}.tmp
trap 'rm -f \"\$tmp_file\"' EXIT
lzc-docker exec ${q_pg} sh -c 'pg_dump -U \"\${POSTGRES_USER:-multica}\" -d \"\${POSTGRES_DB:-multica}\"' | gzip > \"\$tmp_file\"
gzip -t \"\$tmp_file\"
bytes=\$(set +o pipefail; gzip -dc \"\$tmp_file\" | head -c 64 | wc -c)
if [ \"\$bytes\" -le 0 ]; then
  echo 'ERROR: 备份解压内容为空' >&2
  exit 1
fi
mv -f \"\$tmp_file\" ${q_file}
ls -lh ${q_file}"
  ssh_lzc "bash -c $(printf '%q' "$remote_cmd")"
  log "备份完成并通过 gzip -t 与解压非空校验: ${remote_file}"
}

pull_images() {
  require_ssh
  local be web q_be q_web
  be="$(manifest_image backend)"
  web="$(manifest_image web)"
  [[ -n "$be" && -n "$web" ]] || die "无法从 lzc-manifest.yml 解析 backend/web 镜像"
  printf -v q_be '%q' "$be"
  printf -v q_web '%q' "$web"

  log "在微服预拉取镜像:"
  log "  - ${be}"
  log "  - ${web}"
  ssh_lzc "lzc-docker pull ${q_be} && lzc-docker pull ${q_web}"
  log "镜像预拉取完成"
}

write_params() {
  require_ssh
  local force="false"
  if [[ "${1:-}" == "--force" ]]; then
    force="true"
  elif [[ -n "${1:-}" ]]; then
    die "未知参数: $1（用法: $0 params [--force]）"
  fi

  local q_path q_dir default_json q_json
  printf -v q_path '%q' "$LZC_PARAMS_PATH"
  printf -v q_dir '%q' "$(dirname "$LZC_PARAMS_PATH")"

  if [[ "$force" != "true" ]]; then
    if ssh_lzc "test -s ${q_path}"; then
      log "保留微服现有部署参数（${LZC_PARAMS_PATH} 已存在且非空；如需强制重置请使用 --force）"
      return 0
    fi
  fi

  default_json='{"app_env":"production","allow_signup":true,"resend_api_key":"","resend_from_email":"","smtp_host":"","smtp_port":"25","smtp_username":"","smtp_password":"","smtp_from_email":"","pg_db":"multica","pg_user":"multica"}'
  printf -v q_json '%q' "$default_json"
  ssh_lzc "mkdir -p ${q_dir} && printf '%s' ${q_json} > ${q_path}"
  log "已写入默认部署参数: ${LZC_PARAMS_PATH}"
}

wait_for_containers() {
  local expected_tag="$1"
  local max_wait="$2"
  local elapsed=0 step=5
  local state be_img web_img be_st web_st
  local q_be_c q_web_c
  printf -v q_be_c '%q' "${CONTAINER_PREFIX}-backend-1"
  printf -v q_web_c '%q' "${CONTAINER_PREFIX}-web-1"

  while (( elapsed < max_wait )); do
    state="$(ssh_lzc "be_img=\$(lzc-docker inspect --format '{{.Config.Image}}' ${q_be_c} 2>/dev/null || true); \
web_img=\$(lzc-docker inspect --format '{{.Config.Image}}' ${q_web_c} 2>/dev/null || true); \
be_st=\$(lzc-docker inspect --format '{{.State.Status}}' ${q_be_c} 2>/dev/null || true); \
web_st=\$(lzc-docker inspect --format '{{.State.Status}}' ${q_web_c} 2>/dev/null || true); \
printf '%s|%s|%s|%s\n' \"\$be_img\" \"\$web_img\" \"\$be_st\" \"\$web_st\"" 2>/dev/null || true)"
    IFS='|' read -r be_img web_img be_st web_st <<< "$state"
    if [[ "$be_img" == *":${expected_tag}" && "$web_img" == *":${expected_tag}" && "$be_st" == "running" && "$web_st" == "running" ]]; then
      log "  [OK] backend 与 web 已切换为 :${expected_tag} 且处于 running"
      return 0
    fi
    log "  等待容器切换 (${elapsed}s/${max_wait}s): backend=${be_st:-missing}(${be_img##*:}), web=${web_st:-missing}(${web_img##*:})"
    sleep "$step"
    elapsed=$((elapsed + step))
  done
  return 1
}

wait_for_backend_healthy() {
  local expected_tag="$1"
  local max_wait="$2"
  local elapsed=0 step=5
  local state be_img be_st be_health
  local q_be_c
  printf -v q_be_c '%q' "${CONTAINER_PREFIX}-backend-1"

  while (( elapsed < max_wait )); do
    state="$(ssh_lzc "be_img=\$(lzc-docker inspect --format '{{.Config.Image}}' ${q_be_c} 2>/dev/null || true); \
be_st=\$(lzc-docker inspect --format '{{.State.Status}}' ${q_be_c} 2>/dev/null || true); \
be_health=\$(lzc-docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' ${q_be_c} 2>/dev/null || true); \
printf '%s|%s|%s\n' \"\$be_img\" \"\$be_st\" \"\$be_health\"" 2>/dev/null || true)"
    IFS='|' read -r be_img be_st be_health <<< "$state"
    if [[ "$be_img" == *":${expected_tag}" && "$be_st" == "running" && "$be_health" == "healthy" ]]; then
      log "  [OK] backend (:${expected_tag}) 健康检查已通过 (healthy)"
      return 0
    fi
    if [[ "$be_health" == "unhealthy" ]]; then
      warn "backend 健康检查报告 unhealthy (status=${be_st:-missing}, image=${be_img##*:})"
      return 1
    fi
    if [[ "$be_st" == "exited" || "$be_st" == "dead" ]]; then
      warn "backend 容器已异常退出 (status=${be_st}, image=${be_img##*:})"
      return 1
    fi
    log "  等待 backend 健康检查就绪 (${elapsed}s/${max_wait}s): status=${be_st:-missing}, health=${be_health:-missing}"
    sleep "$step"
    elapsed=$((elapsed + step))
  done
  return 1
}

install_lpk_file() {
  require_ssh
  local lpk="$1"
  local expected_tag="$2"
  [[ -f "$lpk" ]] || die "LPK 文件不存在: $lpk"

  local base remote_lpk q_remote q_pkg install_out="" install_rc=0 ok="false"
  base="$(basename "$lpk")"
  remote_lpk="/tmp/${base}"
  printf -v q_remote '%q' "$remote_lpk"
  printf -v q_pkg '%q' "$PKG_ID"

  log "上传 LPK: ${lpk}"
  scp -o BatchMode=yes -- "$lpk" "${LZC_SSH}:${remote_lpk}"

  log "执行原地升级（客户端若返回 Request timed out，后台安装仍会继续）..."
  set +e
  install_out="$(ssh_lzc "/lzcsys/bin/lpk-manager install ${q_remote}" 2>&1)"
  install_rc=$?
  set -e
  if [[ -n "$install_out" ]]; then
    log "$install_out"
  fi
  if [[ "$install_rc" -ne 0 ]]; then
    warn "lpk-manager install 返回码 ${install_rc}（常见为客户端超时），继续通过容器状态核实（暂不清理远端临时 LPK）..."
  fi

  write_params

  if wait_for_containers "$expected_tag" 180; then
    ok="true"
  else
    warn "install 后 180s 内容器尚未全部切换至 :${expected_tag}，尝试补执行一次 lpk-manager start..."
    ssh_lzc "timeout 120 /lzcsys/bin/lpk-manager start ${q_pkg} | tail -n 5" || true
    if wait_for_containers "$expected_tag" 120; then
      ok="true"
    fi
  fi

  if [[ "$ok" == "true" ]]; then
    if wait_for_backend_healthy "$expected_tag" "$MULTICA_HEALTH_WAIT_SECONDS"; then
      ssh_lzc "rm -f ${q_remote}" || true
      return 0
    fi
    ssh_lzc "rm -f ${q_remote}" || true
    ssh_lzc "lzc-docker ps -a --filter name=${CONTAINER_PREFIX}" || true
    die "backend (:${expected_tag}) 未在 ${MULTICA_HEALTH_WAIT_SECONDS}s 内达到 healthy，请检查迁移与容器日志"
  fi

  ssh_lzc "rm -f ${q_remote}" || true
  ssh_lzc "lzc-docker ps -a --filter name=${CONTAINER_PREFIX}" || true
  die "服务端未能切换至 :${expected_tag}，请检查微服容器状态与日志"
}

find_latest_top_lpk() {
  local -a lpks=()
  local best="" best_mtime=0 f mtime
  shopt -s nullglob
  lpks=("$APPDIR"/"${PKG_ID}"-*.lpk)
  shopt -u nullglob
  [[ "${#lpks[@]}" -gt 0 ]] || die "顶层未找到 ${PKG_ID}-*.lpk，请先执行 ./build.sh lpk 或 ./build.sh bump <版本>"
  for f in "${lpks[@]}"; do
    mtime="$(stat -c '%Y' -- "$f")"
    if (( mtime >= best_mtime )); then
      best_mtime="$mtime"
      best="$f"
    fi
  done
  printf '%s\n' "$best"
}

install_app() {
  local lpk lpk_base pkg_ver expected_tag
  lpk="$(find_latest_top_lpk)"
  lpk_base="$(basename "$lpk")"
  pkg_ver="$(current_pkg_version)"
  expected_tag="v${pkg_ver}"

  if [[ "$lpk_base" != "${PKG_ID}-v${pkg_ver}.lpk" && "$lpk_base" != "${PKG_ID}-${pkg_ver}.lpk" ]]; then
    die "待安装 LPK (${lpk_base}) 与 package.yml 版本 (${pkg_ver}) 不一致，请先执行 ./build.sh lpk 或 ./build.sh bump ${pkg_ver}"
  fi

  install_lpk_file "$lpk" "$expected_tag"
  log "服务端安装完成且 backend 已 healthy，建议继续执行 ./build.sh upgrade-runtime 与 ./build.sh verify"
}

detect_agent_context() {
  if [[ -n "${MULTICA_TASK_ID:-}" ]]; then
    return 0
  fi
  if [[ -f ".multica/daemon_task_context.json" || -f "$APPDIR/../.multica/daemon_task_context.json" ]]; then
    return 0
  fi
  return 1
}

upgrade_runtime() {
  require_cmd curl
  require_cmd tar
  require_cmd sha256sum
  require_cmd install
  require_cmd jq

  local input="${1:-}"
  if [[ -z "$input" ]]; then
    input="$(current_pkg_version)"
  fi
  normalize_version "$input"

  local arch asset_name base_url cli_dir tmpdir sum_line extracted_bin tmp_target
  arch="$(cli_arch)"
  asset_name="multica-cli-${VER}-linux-${arch}.tar.gz"
  base_url="https://github.com/${GITHUB_REPO}/releases/download/${TAG}"
  cli_dir="$(dirname "$CLI_BIN")"

  [[ -d "$cli_dir" && -w "$cli_dir" ]] || die "目标目录不可写: ${cli_dir}"

  tmpdir="$(mktemp -d)"
  CLEANUP_TMPDIR="$tmpdir"

  log "下载 ${asset_name} 与 checksums.txt（版本 ${TAG}）..."
  curl -fsSL --connect-timeout 15 --max-time 300 "${base_url}/${asset_name}" -o "${tmpdir}/${asset_name}"
  curl -fsSL --connect-timeout 15 --max-time 60 "${base_url}/checksums.txt" -o "${tmpdir}/checksums.txt"

  sum_line="$(awk -v f="$asset_name" '$2 == f || $2 == "*" f { print; exit }' "${tmpdir}/checksums.txt")"
  [[ -n "$sum_line" ]] || die "checksums.txt 中未找到 ${asset_name} 的校验值"

  (
    cd "$tmpdir"
    printf '%s\n' "$sum_line" | sha256sum -c -
  )

  tar -xzf "${tmpdir}/${asset_name}" -C "$tmpdir"
  extracted_bin="$(find "$tmpdir" -maxdepth 3 -type f -name multica -print -quit)"
  [[ -n "$extracted_bin" ]] || die "归档 ${asset_name} 中未找到 multica 二进制"

  tmp_target="${cli_dir}/.multica.new.$$"
  CLEANUP_TMP_TARGET="$tmp_target"
  install -m 755 "$extracted_bin" "$tmp_target"
  mv -f "$tmp_target" "$CLI_BIN"
  CLEANUP_TMP_TARGET=""
  log "已原子替换 CLI: ${CLI_BIN}"
  "$CLI_BIN" --version

  local status_json="" daemon_status="" active_tasks=""
  if status_json="$("$CLI_BIN" daemon status --output json 2>/dev/null)"; then
    daemon_status="$(printf '%s' "$status_json" | jq -r '.status // "unknown"')"
    active_tasks="$(printf '%s' "$status_json" | jq -r '.active_task_count // -1')"
  else
    daemon_status="stopped"
    active_tasks="0"
  fi

  if detect_agent_context; then
    log "磁盘 CLI 已更新至 ${VER}；检测到当前处于 Agent 任务上下文，跳过 daemon restart。"
    log "daemon 将在活跃任务排空后由内置 auto-reload（经 ${DAEMON_SERVICE_NAME} RestartForceExitStatus=42）自动热重载。"
    return 0
  fi

  if [[ "$daemon_status" == "stopped" ]]; then
    log "磁盘 CLI 已更新至 ${VER}；当前 daemon 未运行，无需重启。"
    return 0
  fi

  if [[ ! "$active_tasks" =~ ^[0-9]+$ ]]; then
    warn "无法安全读取 active_task_count（当前值: ${active_tasks}），跳过 daemon restart。"
    log "请人工确认无活跃任务后执行: ${CLI_BIN} daemon restart"
    return 0
  fi

  if (( active_tasks > 0 )); then
    log "磁盘 CLI 已更新至 ${VER}；检测到活跃任务 (${active_tasks})，跳过 daemon restart。"
    log "daemon 将在任务排空后由内置 auto-reload（经 ${DAEMON_SERVICE_NAME} RestartForceExitStatus=42）自动热重载。"
    return 0
  fi

  log "无活跃任务且位于人工终端，执行 ${CLI_BIN} daemon restart..."
  "$CLI_BIN" daemon restart

  local after_json="" after_ver="unknown" after_status="unknown" attempt=0 max_attempts=20
  while (( attempt < max_attempts )); do
    if after_json="$("$CLI_BIN" daemon status --output json 2>/dev/null)"; then
      after_ver="$(printf '%s' "$after_json" | jq -r '.cli_version // "unknown"')"
      after_status="$(printf '%s' "$after_json" | jq -r '.status // "unknown"')"
      if [[ "$after_status" == "running" && "$after_ver" == "$VER" ]]; then
        log "重启后 daemon 状态: status=${after_status}, cli_version=${after_ver}"
        return 0
      fi
    else
      after_status="starting"
      after_ver="unknown"
    fi
    attempt=$((attempt + 1))
    sleep 1
  done
  die "重启后 ${max_attempts}s 内 daemon 未就绪 (status=${after_status}, cli_version=${after_ver}, 期望 running / ${VER})"
}

probe_https_endpoint() {
  local label="$1"
  local url="$2"
  local expect="$3"
  local host probe_url code resolve_ip

  url="${url%/}"
  probe_url="${url}/"
  host="${url#https://}"
  host="${host#http://}"
  host="${host%%/*}"
  host="${host%%:*}"

  code="$(curl -sS --connect-timeout 10 --max-time 10 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  if [[ -z "$code" || "$code" == "000" ]]; then
    # 本机 DNS 未解析时，回退经微服 getent hosts 获取地址并用 --resolve 探测
    resolve_ip="$(ssh_lzc "getent hosts $(printf '%q' "$host") | awk 'NR==1{print \$1}'" 2>/dev/null || true)"
    if [[ -n "$resolve_ip" ]]; then
      if [[ "$resolve_ip" == *:* ]]; then
        resolve_ip="[${resolve_ip}]"
      fi
      code="$(curl -sk --connect-timeout 10 --max-time 10 --resolve "${host}:443:${resolve_ip}" -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
      [[ -n "$code" ]] || code="000"
      log "  ${label} (${probe_url}, --resolve ${resolve_ip}): HTTP ${code} (期望 ${expect})"
    else
      log "  ${label} (${probe_url}): 无法解析主机名 ${host}"
      return 1
    fi
  else
    log "  ${label} (${probe_url}): HTTP ${code} (期望 ${expect})"
  fi

  [[ "$code" == "$expect" ]]
}

verify_all() {
  require_ssh
  require_cmd jq
  require_cmd curl

  local expected_ver expected_tag failed=0
  expected_ver="$(current_pkg_version)"
  expected_tag="v${expected_ver}"

  log "=== 1. 微服容器状态与镜像版本（期望 ${expected_tag}）==="
  local ps_out readyz
  ps_out="$(ssh_lzc "lzc-docker inspect --format '{{.Name}}|{{.Config.Image}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' ${CONTAINER_PREFIX}-postgres-1 ${CONTAINER_PREFIX}-backend-1 ${CONTAINER_PREFIX}-web-1 ${CONTAINER_PREFIX}-app-1")" || {
    warn "读取微服容器状态失败"
    failed=1
  }
  if [[ -n "${ps_out:-}" ]]; then
    log "$ps_out"
    local name image status health
    while IFS='|' read -r name image status health; do
      name="${name#/}"
      case "$name" in
        "${CONTAINER_PREFIX}-backend-1"|"${CONTAINER_PREFIX}-web-1")
          if [[ "$image" != *":${expected_tag}" ]]; then
            warn "${name} 镜像 tag (${image}) 与期望 ${expected_tag} 不一致"
            failed=1
          fi
          if [[ "$status" != "running" ]]; then
            warn "${name} 状态非 running: ${status}"
            failed=1
          fi
          if [[ "$name" == "${CONTAINER_PREFIX}-backend-1" && "$health" != "healthy" ]]; then
            warn "${name} 健康检查未通过: ${health}"
            failed=1
          fi
          ;;
        "${CONTAINER_PREFIX}-postgres-1"|"${CONTAINER_PREFIX}-app-1")
          if [[ "$health" != "healthy" ]]; then
            warn "${name} 健康检查未通过: ${health}"
            failed=1
          fi
          ;;
      esac
    done <<< "$ps_out"
  fi

  log "=== 2. Backend /readyz ==="
  readyz="$(ssh_lzc "lzc-docker exec ${CONTAINER_PREFIX}-backend-1 wget -q -O- http://localhost:8080/readyz" 2>/dev/null || true)"
  log "  ${readyz:-<empty>}"
  if [[ "$readyz" != *'"db":"ok"'* || "$readyz" != *'"migrations":"ok"'* ]]; then
    warn "/readyz 未同时满足 db=ok 与 migrations=ok"
    failed=1
  fi

  log "=== 3. HTTPS 网关入口 ==="
  local app_url="${MULTICA_APP_URL:-}" server_url="${MULTICA_SERVER_URL:-}"
  if [[ -z "$app_url" && -f "$MULTICA_CONFIG" ]]; then
    app_url="$(jq -r '.app_url // empty' "$MULTICA_CONFIG")"
  fi
  if [[ -z "$server_url" && -f "$MULTICA_CONFIG" ]]; then
    server_url="$(jq -r '.server_url // empty' "$MULTICA_CONFIG")"
  fi
  if [[ -n "$app_url" ]]; then
    if ! probe_https_endpoint "Web" "$app_url" "200"; then
      warn "Web 入口探测未返回 200"
      failed=1
    fi
  else
    warn "未配置 MULTICA_APP_URL 且未在 ${MULTICA_CONFIG} 中找到 app_url，跳过 Web 入口探测"
  fi
  if [[ -n "$server_url" ]]; then
    if ! probe_https_endpoint "API" "$server_url" "404"; then
      warn "API 入口探测未返回 404"
      failed=1
    fi
  else
    warn "未配置 MULTICA_SERVER_URL 且未在 ${MULTICA_CONFIG} 中找到 server_url，跳过 API 入口探测"
  fi

  log "=== 4. 本地 Runtime 与心跳 ==="
  if [[ -x "$CLI_BIN" ]]; then
    local cli_ver_out djson dver dstatus dactive
    cli_ver_out="$("$CLI_BIN" --version 2>&1 || true)"
    log "  CLI: ${cli_ver_out}"
    if [[ ! "$cli_ver_out" =~ (^|[^0-9.])v?${expected_ver//./\\.}([^0-9.]|$) ]]; then
      warn "磁盘 CLI 版本 (${cli_ver_out}) 与 package.yml (${expected_ver}) 不一致"
      failed=1
    fi
    if djson="$("$CLI_BIN" daemon status --output json 2>/dev/null)"; then
      dver="$(printf '%s' "$djson" | jq -r '.cli_version // "unknown"')"
      dstatus="$(printf '%s' "$djson" | jq -r '.status // "unknown"')"
      dactive="$(printf '%s' "$djson" | jq -r '.active_task_count // "unknown"')"
      log "  Daemon: status=${dstatus}, cli_version=${dver}, active_task_count=${dactive}"
      if [[ "$dstatus" != "running" ]]; then
        warn "daemon 状态非 running: ${dstatus}"
        failed=1
      fi
      if [[ "$dver" != "$expected_ver" ]]; then
        warn "daemon cli_version (${dver}) 与 package.yml (${expected_ver}) 尚未锁步一致"
        failed=1
      fi
    else
      warn "未能读取 daemon 状态（daemon 可能未运行）"
      failed=1
    fi
  else
    warn "未找到可执行 CLI: ${CLI_BIN}"
    failed=1
  fi

  if [[ -f "$DAEMON_LOG" ]]; then
    log "  最近 WS ack 心跳:"
    grep -a 'WS recently acked' "$DAEMON_LOG" | tail -n 3 | sed 's/^/    /' || log "    <无匹配记录>"
  fi

  if [[ "$failed" -ne 0 ]]; then
    die "verify 存在未通过项，请检查上方 WARN 信息"
  fi
  log "verify 全部检查项通过"
}

rollback_app() {
  local target="" with_runtime="false" assume_yes="false"
  shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --with-runtime) with_runtime="true" ;;
      --yes) assume_yes="true" ;;
      -*) die "未知选项: $1" ;;
      *)
        [[ -z "$target" ]] || die "只能指定一个回滚目标版本或 LPK 路径"
        target="$1"
        ;;
    esac
    shift
  done

  [[ -n "$target" ]] || die "用法: $0 rollback <X.Y.Z|vX.Y.Z|lpk路径> [--with-runtime] [--yes]"

  local lpk="" rb_ver="" rb_tag=""
  if [[ -f "$target" ]]; then
    lpk="$target"
    if [[ "$(basename "$lpk")" =~ -v?([0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?)\.lpk$ ]]; then
      normalize_version "${BASH_REMATCH[1]}"
      rb_ver="$VER"
      rb_tag="$TAG"
    else
      die "无法从 LPK 文件名推断目标版本: $(basename "$lpk")"
    fi
  else
    normalize_version "$target"
    rb_ver="$VER"
    rb_tag="$TAG"
    local cand
    for cand in \
      "$APPDIR/rollback/${PKG_ID}-v${rb_ver}.lpk" \
      "$APPDIR/rollback/${PKG_ID}-${rb_ver}.lpk" \
      "$APPDIR/${PKG_ID}-v${rb_ver}.lpk" \
      "$APPDIR/${PKG_ID}-${rb_ver}.lpk"; do
      if [[ -f "$cand" ]]; then
        lpk="$cand"
        break
      fi
    done
    [[ -n "$lpk" ]] || die "未在 $APPDIR/rollback/ 或顶层找到 ${rb_ver} 对应的 LPK 文件"
  fi

  warn "即将回滚服务端至 ${rb_tag}（${lpk}）。"
  warn "注意：若当前版本相对 ${rb_tag} 包含单向数据库迁移，必须先按 UPGRADE.md 从 ${LZC_BACKUP_DIR}/ 恢复数据库备份再执行回滚！"

  if [[ "$assume_yes" != "true" ]]; then
    if [[ ! -t 0 ]]; then
      die "非交互环境请显式传入 --yes 确认回滚"
    fi
    local answer=""
    read -r -p "确认继续回滚服务端? [y/N] " answer
    case "$answer" in
      y|Y|yes|YES) ;;
      *) log "已取消回滚"; return 0 ;;
    esac
  fi

  install_lpk_file "$lpk" "$rb_tag"
  if [[ "$with_runtime" == "true" ]]; then
    upgrade_runtime "$rb_ver"
  else
    log "提示: 如需同步回退本地 CLI，请执行 ./build.sh upgrade-runtime ${rb_ver}"
  fi
}

usage() {
  cat <<'EOF'
用法: ./build.sh <子命令> [参数]

子命令:
  check [vX.Y.Z]                  预检最新稳定版或指定版本的 ghcr 镜像与 CLI 发行包
  bump <X.Y.Z|vX.Y.Z>             预检 + 归档旧 LPK + 改版本号 + 构建新 LPK
  lpk                             归档顶层旧 LPK 并构建新 LPK
  backup                          微服 PostgreSQL pg_dump 备份 + 解压非空校验
  pull                            在微服预拉取 manifest 中的 backend/web 镜像
  params [--force]                非破坏性检查/兜底写入部署参数
  install                         上传顶层最新 LPK 并无竞态原地升级
  upgrade-runtime [X.Y.Z|vX.Y.Z]  锁步升级本地 CLI（默认取 package.yml 版本）
  verify                          端到端验证容器、/readyz、HTTPS 入口与 daemon 心跳
  rollback <版本|lpk路径> [--with-runtime] [--yes]
                                  应急回滚服务端 LPK（可选联动回退本地 CLI）
EOF
}

cmd="${1:-lpk}"
case "$cmd" in
  sync|copy)
    die "Multica 直引 ghcr.io 官方版本镜像，已禁用 ${cmd} 以防篡改 manifest"
    ;;
  check)
    check_release "${2:-}"
    ;;
  bump)
    bump_version "${2:-}"
    ;;
  lpk)
    build_lpk
    ;;
  backup)
    backup_db
    ;;
  pull)
    pull_images
    ;;
  params)
    write_params "${2:-}"
    ;;
  install)
    install_app
    ;;
  upgrade-runtime)
    upgrade_runtime "${2:-}"
    ;;
  verify)
    verify_all
    ;;
  rollback)
    rollback_app "$@"
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    usage >&2
    exit 1
    ;;
esac
