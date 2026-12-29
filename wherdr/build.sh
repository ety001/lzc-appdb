#!/usr/bin/env bash
# wherdr 懒猫微服 LPK 构建、升级与运维工具
#
# 用法：
#   ./build.sh check [--json]                   # 检查 afloury/wherdr 最新正式版 Release 与 herdr-core 最新版
#   ./build.sh bump <wherdr_ref> [hc_version]   # 更新 build.sh / Dockerfile / package.yml / README.md
#   ./build.sh image                            # 构建并推送镜像到 Docker Hub（可通过 PLATFORMS / BUILDX_BUILDER 覆盖）
#   ./build.sh copy                             # 同步镜像到懒猫官方源并回写 lzc-manifest.yml
#   ./build.sh lpk                              # 归档顶层旧 LPK 并构建新 .lpk（不提交到 Git）
#   ./build.sh backup [标签]                    # 备份微服持久化数据目录（0600 权限 + gzip -t + 保留最近 N 份）
#   ./build.sh install                          # 上传 LPK 并通过 lpk-manager 原地升级（无 start 竞态）
#   ./build.sh verify                           # 验收容器镜像、健康检查、/api/health、hc 版本与 JSON-RPC
#   ./build.sh transfer [lpk路径]               # 原子上传 LPK 到 nuc:~/tmp/ 并做 SHA256 校验
#   ./build.sh rollback <版本|lpk路径> [--yes]  # 回滚微服至历史 LPK 并等待 healthy
#   ./build.sh upgrade [wherdr_ref] [hc_ver]    # 一键手动升级：check -> backup -> bump -> image -> copy -> lpk -> install -> verify -> transfer
#
# 私有环境配置（如 LZC_SSH）请放在同目录 .env.local（参考 .env.local.example）或通过环境变量传入。
set -euo pipefail

APPDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------------------
# 版本默认值（由 `./build.sh bump` 维护，请勿随意改动赋值格式）
# ---------------------------------------------------------------------------
DEFAULT_WHERDR_VERSION="98d88e9343246846adbc2ab93ab398ad7e0ac560"
DEFAULT_HC_VERSION="0.1.23"
DEFAULT_IMAGE_TAG="3.2.5-dev.98d88e9-hc0.1.23"

# ---------------------------------------------------------------------------
# 环境加载（命令行 / 外部环境变量优先级高于 .env.local，支持空值覆盖）
# ---------------------------------------------------------------------------
ENV_OVERRIDE_KEYS=(
  LZC_SSH
  LZC_BACKUP_DIR
  BACKUP_KEEP_COUNT
  DOCKERHUB_USER
  WHERDR_VERSION
  HC_VERSION
  IMAGE_TAG
  PLATFORMS
  BUILDX_BUILDER
  NUC_SSH
  NUC_TMP_DIR
  WHERDR_HEALTH_WAIT_SECONDS
  GITHUB_TOKEN
  GH_TOKEN
)
declare -A CALLER_ENV_OVERRIDES=()
for _k in "${ENV_OVERRIDE_KEYS[@]}"; do
  if [[ -v "$_k" ]]; then
    CALLER_ENV_OVERRIDES["$_k"]="${!_k}"
  fi
done

if [[ -f "${APPDIR}/.env.local" && ! -L "${APPDIR}/.env.local" ]]; then
  _env_mode="$(stat -c '%a' -- "${APPDIR}/.env.local")"
  if [[ "$_env_mode" != "600" && "$_env_mode" != "400" ]]; then
    printf 'WARN: %s 权限为 %s，建议执行 chmod 600\n' "${APPDIR}/.env.local" "$_env_mode" >&2
  fi
  unset _env_mode
  # shellcheck disable=SC1091
  source "${APPDIR}/.env.local"
elif [[ -L "${APPDIR}/.env.local" ]]; then
  printf 'ERROR: 拒绝加载符号链接配置文件: %s\n' "${APPDIR}/.env.local" >&2
  exit 1
fi

for _k in "${!CALLER_ENV_OVERRIDES[@]}"; do
  printf -v "$_k" '%s' "${CALLER_ENV_OVERRIDES[$_k]}"
done
unset _k CALLER_ENV_OVERRIDES

PKG_ID="ink.akawa.ety001.wherdr"
CONTAINER_PREFIX="inkakawaety001wherdr"
GITHUB_REPO="afloury/wherdr"
HC_LATEST_MANIFEST_URL="https://releases.herdr.dev/core/latest.json"
HC_MANIFEST_BASE_URL="https://releases.herdr.dev/core"

DOCKERHUB_USER="${DOCKERHUB_USER:-ety001}"
PLATFORMS="${PLATFORMS:-linux/amd64}"
BUILDX_BUILDER="${BUILDX_BUILDER:-}"
LZC_SSH="${LZC_SSH:-}"
LZC_BACKUP_DIR="${LZC_BACKUP_DIR:-/lzcsys/data/wherdr-backup}"
BACKUP_KEEP_COUNT="${BACKUP_KEEP_COUNT:-10}"
NUC_SSH="${NUC_SSH:-nuc}"
NUC_TMP_DIR="${NUC_TMP_DIR:-~/tmp}"
WHERDR_HEALTH_WAIT_SECONDS="${WHERDR_HEALTH_WAIT_SECONDS:-180}"

_wherdr_override="${WHERDR_VERSION:-}"
_hc_override="${HC_VERSION:-}"
WHERDR_VERSION="${WHERDR_VERSION:-$DEFAULT_WHERDR_VERSION}"
HC_VERSION="${HC_VERSION:-$DEFAULT_HC_VERSION}"
if [[ -n "${IMAGE_TAG:-}" ]]; then
  :
elif [[ -n "$_wherdr_override" || -n "$_hc_override" ]]; then
  IMAGE_TAG="${WHERDR_VERSION}-hc${HC_VERSION}"
else
  IMAGE_TAG="${DEFAULT_IMAGE_TAG}"
fi
unset _wherdr_override _hc_override

IMAGE_REF="${DOCKERHUB_USER}/wherdr:${IMAGE_TAG}"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=3)

log()  { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少依赖命令: $1"
}

require_ssh() {
  [[ -n "$LZC_SSH" ]] || die "未配置 LZC_SSH，请在环境变量或 ${APPDIR}/.env.local 中设置（参考 .env.local.example）"
  require_cmd ssh
  require_cmd timeout
}

ssh_lzc() {
  timeout -k 10 60 ssh "${SSH_OPTS[@]}" -- "$LZC_SSH" "$@"
}

ssh_lzc_long() {
  local secs="$1"
  shift
  timeout -k 10 "$secs" ssh "${SSH_OPTS[@]}" -- "$LZC_SSH" "$@"
}

ssh_nuc() {
  timeout -k 10 120 ssh "${SSH_OPTS[@]}" -- "$NUC_SSH" "$@"
}

# ---------------------------------------------------------------------------
# 版本读取与校验
# ---------------------------------------------------------------------------
current_pkg_version() {
  awk '/^version:[[:space:]]*/{print $2; exit}' "${APPDIR}/package.yml" | tr -d "\"'\r"
}

manifest_image() {
  python3 - "${APPDIR}/lzc-manifest.yml" <<'PY'
import re, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    lines = fh.readlines()
in_services = False
in_wherdr = False
for line in lines:
    if re.match(r"^services:\s*$", line):
        in_services = True
        in_wherdr = False
        continue
    if in_services and re.match(r"^[^\s#]", line):
        in_services = False
        in_wherdr = False
    if in_services and re.match(r"^  wherdr:\s*$", line):
        in_wherdr = True
        continue
    if in_wherdr and re.match(r"^  [^\s#]", line):
        in_wherdr = False
    if in_wherdr:
        m = re.match(r"^\s+image:\s*(\S+)", line)
        if m:
            print(m.group(1).strip("\"'"))
            sys.exit(0)
sys.exit(1)
PY
}

fetch_latest_wherdr_json() {
  if command -v gh >/dev/null 2>&1; then
    local out
    if out="$(timeout 30 gh api "repos/${GITHUB_REPO}/releases/latest" 2>/dev/null)" && [[ -n "$out" ]]; then
      printf '%s' "$out"
      return 0
    fi
  fi
  require_cmd curl
  local -a hdrs=(-H "Accept: application/vnd.github+json")
  local tok="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  if [[ -n "$tok" ]]; then
    hdrs+=(-H "Authorization: Bearer ${tok}")
  fi
  curl -fsSL --connect-timeout 15 --max-time 30 "${hdrs[@]}" \
    "https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
}

fetch_latest_hc_json() {
  require_cmd curl
  curl -fsSL --connect-timeout 15 --max-time 30 "${HC_LATEST_MANIFEST_URL}"
}

verify_hc_manifest() {
  local ver="$1"
  local url="${HC_MANIFEST_BASE_URL}/${ver}/manifest.json"
  local tmpf
  tmpf="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f -- $(printf '%q' "$tmpf")" RETURN
  curl -fsSL --connect-timeout 15 --max-time 30 "$url" -o "$tmpf" || die "无法获取 herdr-core manifest: ${url}"
  python3 - "$tmpf" "$ver" "$PLATFORMS" <<'PY'
import json, re, sys

path, want, platforms = sys.argv[1:4]
with open(path, encoding="utf-8") as fh:
    m = json.load(fh)
if m.get("version") != want:
    print(f"ERROR: manifest version mismatch: got {m.get('version')}, want {want}", file=sys.stderr)
    sys.exit(1)
targets_needed = ["linux-x86_64"]
if "arm64" in platforms or "aarch64" in platforms:
    targets_needed.append("linux-aarch64")
for tname in targets_needed:
    t = (m.get("targets") or {}).get(tname) or {}
    t_url = t.get("url", "")
    t_sha = t.get("sha256", "")
    if not t_url.startswith("https://") or not re.fullmatch(r"[0-9a-fA-F]{64}", t_sha):
        print(f"ERROR: invalid {tname} target in manifest for {want}", file=sys.stderr)
        sys.exit(1)
PY
}

# ---------------------------------------------------------------------------
# check
# ---------------------------------------------------------------------------
check_updates() {
  require_cmd python3
  require_cmd jq
  local json_mode="false"
  if [[ "${1:-}" == "--json" ]]; then
    json_mode="true"
  elif [[ -n "${1:-}" ]]; then
    die "未知参数: $1（用法: $0 check [--json]）"
  fi

  local cur_pkg cur_ref cur_hc tmpdir result_json
  cur_pkg="$(current_pkg_version)"
  cur_ref="${DEFAULT_WHERDR_VERSION}"
  cur_hc="${DEFAULT_HC_VERSION}"

  tmpdir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf -- $(printf '%q' "$tmpdir")" RETURN

  fetch_latest_wherdr_json >"${tmpdir}/wherdr.json" || die "查询 GitHub Release 失败: ${GITHUB_REPO}"
  fetch_latest_hc_json >"${tmpdir}/hc.json" || die "查询 herdr-core manifest 失败: ${HC_LATEST_MANIFEST_URL}"

  result_json="$(python3 - "$cur_pkg" "$cur_ref" "$cur_hc" "${tmpdir}/wherdr.json" "${tmpdir}/hc.json" "$PLATFORMS" <<'PY'
import json, re, sys

cur_pkg, cur_ref, cur_hc, w_path, h_path, platforms = sys.argv[1:7]
with open(w_path, encoding="utf-8") as fh:
    w = json.load(fh)
with open(h_path, encoding="utf-8") as fh:
    h = json.load(fh)

if w.get("draft") or w.get("prerelease"):
    print("ERROR: releases/latest returned draft or prerelease", file=sys.stderr)
    sys.exit(1)

SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9]\d*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?"
    r"(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)

def parse_semver(v: str):
    v = v.strip()
    if v.startswith("v"):
        v = v[1:]
    m = SEMVER_RE.fullmatch(v)
    if not m:
        raise ValueError(f"invalid semver: {v!r}")
    nums = (int(m.group(1)), int(m.group(2)), int(m.group(3)))
    pre = m.group(4).split(".") if m.group(4) else None
    build = m.group(5)
    return nums, pre, build

def cmp_semver(a: str, b: str) -> int:
    an, ap, _ = parse_semver(a)
    bn, bp, _ = parse_semver(b)
    if an != bn:
        return 1 if an > bn else -1
    if ap is None and bp is None:
        return 0
    if ap is None:
        return 1
    if bp is None:
        return -1
    for x, y in zip(ap, bp):
        if x == y:
            continue
        xn, yn = x.isdigit(), y.isdigit()
        if xn and yn:
            return 1 if int(x) > int(y) else -1
        if xn != yn:
            return -1 if xn else 1
        return 1 if x > y else -1
    if len(ap) == len(bp):
        return 0
    return 1 if len(ap) > len(bp) else -1

w_tag = (w.get("tag_name") or "").strip()
_, _, w_build = parse_semver(w_tag)
if w_build is not None:
    raise ValueError(f"unsupported build metadata in wherdr tag: {w_tag!r}")
w_ver = w_tag[1:] if w_tag.startswith("v") else w_tag
w_url = (w.get("html_url") or "").strip()
w_pub = (w.get("published_at") or "").strip()
w_body = (w.get("body") or "").strip()

h_ver = (h.get("version") or "").strip()
_, _, h_build = parse_semver(h_ver)
if h_build is not None:
    raise ValueError(f"unsupported build metadata in herdr-core version: {h_ver!r}")
h_notes = (h.get("notes") or "").strip()

targets_needed = ["linux-x86_64"]
if "arm64" in platforms or "aarch64" in platforms:
    targets_needed.append("linux-aarch64")
for tname in targets_needed:
    t = (h.get("targets") or {}).get(tname) or {}
    t_url = (t.get("url") or "").strip()
    t_sha = (t.get("sha256") or "").strip()
    if not t_url.startswith("https://") or not re.fullmatch(r"[0-9a-fA-F]{64}", t_sha):
        print(f"ERROR: invalid herdr-core {tname} target for {h_ver}", file=sys.stderr)
        sys.exit(1)

h_url = ((h.get("targets") or {}).get("linux-x86_64") or {}).get("url", "").strip()

w_upd = cmp_semver(w_ver, cur_pkg) > 0
h_upd = cmp_semver(h_ver, cur_hc) > 0

print(json.dumps({
    "current_pkg_version": cur_pkg,
    "current_wherdr_ref": cur_ref,
    "current_hc_version": cur_hc,
    "latest_wherdr_tag": w_tag,
    "latest_wherdr_version": w_ver,
    "latest_wherdr_url": w_url,
    "latest_wherdr_published_at": w_pub,
    "latest_wherdr_notes": w_body,
    "wherdr_update_available": w_upd,
    "latest_hc_version": h_ver,
    "latest_hc_notes": h_notes,
    "latest_hc_url": h_url,
    "hc_update_available": h_upd,
}, ensure_ascii=False))
PY
)"

  if [[ "$json_mode" == "true" ]]; then
    printf '%s\n' "$result_json"
    return 0
  fi

  local lw_tag lw_pub w_upd lh_ver h_upd
  lw_tag="$(printf '%s' "$result_json" | jq -r '.latest_wherdr_tag')"
  lw_pub="$(printf '%s' "$result_json" | jq -r '.latest_wherdr_published_at')"
  w_upd="$(printf '%s' "$result_json" | jq -r '.wherdr_update_available')"
  lh_ver="$(printf '%s' "$result_json" | jq -r '.latest_hc_version')"
  h_upd="$(printf '%s' "$result_json" | jq -r '.hc_update_available')"

  log "wherdr:"
  log "  当前 package.yml : ${cur_pkg} (ref: ${cur_ref})"
  log "  最新 Release     : ${lw_tag} (${lw_pub})"
  if [[ "$w_upd" == "true" ]]; then
    log "  状态             : 有新版本可升级"
  else
    log "  状态             : 无更高正式版 Release"
  fi
  log "herdr-core (hc):"
  log "  当前版本         : ${cur_hc}"
  log "  最新版本         : ${lh_ver}"
  if [[ "$h_upd" == "true" ]]; then
    log "  状态             : 有新版本（将在下次 wherdr 升级或手动 bump 时一并更新）"
  else
    log "  状态             : 已是最新"
  fi
}

# ---------------------------------------------------------------------------
# archive / bump / image / copy / lpk
# ---------------------------------------------------------------------------
prune_rollback_dir() {
  [[ -d "${APPDIR}/rollback" ]] || return 0
  python3 - "${APPDIR}/rollback" "${PKG_ID}" "${BACKUP_KEEP_COUNT}" <<'PY'
import pathlib, sys
rb, pkg_id, keep = pathlib.Path(sys.argv[1]), sys.argv[2], int(sys.argv[3])
files = sorted(rb.glob(f"{pkg_id}-*.lpk"), key=lambda p: p.stat().st_mtime, reverse=True)
for old in files[keep:]:
    try:
        old.unlink()
    except OSError:
        pass
PY
}

archive_top_lpks() {
  local -a lpks=()
  local f
  shopt -s nullglob
  lpks=("${APPDIR}"/"${PKG_ID}"-*.lpk)
  shopt -u nullglob
  if (( ${#lpks[@]} == 0 )); then
    return 0
  fi
  mkdir -p "${APPDIR}/rollback"
  for f in "${lpks[@]}"; do
    mv -f -- "$f" "${APPDIR}/rollback/$(basename "$f")"
    log "已归档旧 LPK: rollback/$(basename "$f")"
  done
  if [[ "$BACKUP_KEEP_COUNT" =~ ^[1-9][0-9]*$ ]]; then
    prune_rollback_dir
  fi
}

bump_versions() {
  require_cmd python3
  require_cmd curl
  local input_wherdr="${1:-}"
  local input_hc="${2:-}"
  [[ -n "$input_wherdr" ]] || die "用法: $0 bump <wherdr_tag_or_ver> [hc_version]"

  local semver_re='^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-((0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?$'
  local target_ref target_pkg new_hc new_img_tag

  if [[ "$input_wherdr" =~ $semver_re ]]; then
    target_pkg="${input_wherdr#v}"
    target_ref="v${target_pkg}"
  elif [[ "$input_wherdr" =~ ^[0-9a-f]{7,40}$ ]]; then
    die "bump 仅用于正式 Release 版本（如 v3.2.5）；快照 SHA 请通过环境变量构建"
  else
    die "无效的 wherdr SemVer 版本参数: ${input_wherdr}"
  fi

  if [[ -z "$input_hc" ]]; then
    new_hc="${DEFAULT_HC_VERSION}"
  else
    new_hc="${input_hc#v}"
    [[ "$new_hc" =~ $semver_re ]] || die "无效的 herdr-core SemVer 版本: ${input_hc}"
  fi

  log "校验 herdr-core ${new_hc} manifest (${PLATFORMS})..."
  verify_hc_manifest "$new_hc"

  new_img_tag="${target_ref}-hc${new_hc}"

  python3 - "$APPDIR" "$target_ref" "$target_pkg" "$new_hc" "$new_img_tag" <<'PY'
import pathlib, re, sys

appdir = pathlib.Path(sys.argv[1])
target_ref, target_pkg, new_hc, new_img_tag = sys.argv[2:6]

targets = [
    (
        appdir / "build.sh",
        [
            (r'^DEFAULT_WHERDR_VERSION=".*"$', f'DEFAULT_WHERDR_VERSION="{target_ref}"', "DEFAULT_WHERDR_VERSION"),
            (r'^DEFAULT_HC_VERSION=".*"$', f'DEFAULT_HC_VERSION="{new_hc}"', "DEFAULT_HC_VERSION"),
            (r'^DEFAULT_IMAGE_TAG=".*"$', f'DEFAULT_IMAGE_TAG="{new_img_tag}"', "DEFAULT_IMAGE_TAG"),
        ],
    ),
    (
        appdir / "docker" / "Dockerfile",
        [
            (r'^ARG WHERDR_VERSION=.*$', f'ARG WHERDR_VERSION={target_ref}', "ARG WHERDR_VERSION"),
            (r'^ARG HC_VERSION=.*$', f'ARG HC_VERSION={new_hc}', "ARG HC_VERSION"),
        ],
    ),
    (
        appdir / "package.yml",
        [
            (r'^version:\s*.*$', f'version: {target_pkg}', "version"),
        ],
    ),
]

# 先在内存中完成全部替换与校验，避免半更新状态
staged = []
for path, rules in targets:
    text = path.read_text(encoding="utf-8")
    for pattern, repl, label in rules:
        text, count = re.subn(pattern, repl, text, count=1, flags=re.MULTILINE)
        if count != 1:
            raise RuntimeError(f"{path.name}: 未能精确替换 {label} (matched={count})")
    staged.append((path, text))

rm = appdir / "README.md"
if rm.exists():
    text = rm.read_text(encoding="utf-8")
    text = re.sub(
        r'^- \*\*wherdr\*\*：.*$',
        f'- **wherdr**：`{target_ref}`（包版本 `{target_pkg}`，MIT）',
        text, count=1, flags=re.MULTILINE,
    )
    text = re.sub(
        r'^- \*\*herdr-core \(`hc`\)\*\*：.*$',
        f'- **herdr-core (`hc`)**：`{new_hc}`（Apache-2.0）',
        text, count=1, flags=re.MULTILINE,
    )
    staged.append((rm, text))

for path, content in staged:
    path.write_text(content, encoding="utf-8")
PY

  # 复核更新结果
  [[ "$(current_pkg_version)" == "$target_pkg" ]] || die "package.yml 版本复核失败"
  grep -q "^DEFAULT_WHERDR_VERSION=\"${target_ref}\"$" "${APPDIR}/build.sh" || die "build.sh DEFAULT_WHERDR_VERSION 复核失败"
  grep -q "^DEFAULT_HC_VERSION=\"${new_hc}\"$" "${APPDIR}/build.sh" || die "build.sh DEFAULT_HC_VERSION 复核失败"
  grep -q "^DEFAULT_IMAGE_TAG=\"${new_img_tag}\"$" "${APPDIR}/build.sh" || die "build.sh DEFAULT_IMAGE_TAG 复核失败"
  grep -q "^ARG WHERDR_VERSION=${target_ref}$" "${APPDIR}/docker/Dockerfile" || die "Dockerfile WHERDR_VERSION 复核失败"
  grep -q "^ARG HC_VERSION=${new_hc}$" "${APPDIR}/docker/Dockerfile" || die "Dockerfile HC_VERSION 复核失败"

  log "已完成版本更新:"
  log "  wherdr     : ${target_ref} (package.yml: ${target_pkg})"
  log "  herdr-core : ${new_hc}"
  log "  image tag  : ${new_img_tag}"
}

build_image() {
  require_cmd docker
  require_cmd timeout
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
  log "构建并推送 ${IMAGE_REF} (${PLATFORMS}) ..."
  timeout -k 30 1800 docker "${args[@]}" "${APPDIR}/docker"
}

copy_image() {
  require_cmd lzc-cli
  require_cmd python3
  require_cmd timeout
  local raw copied
  log "同步 ${IMAGE_REF} 到懒猫 registry ..."
  raw="$(timeout -k 15 300 lzc-cli appstore copy-image "${IMAGE_REF}" 2>&1)" || die "lzc-cli appstore copy-image 失败: ${raw}"
  copied="$(printf '%s\n' "$raw" | python3 -c '
import re, sys
s = re.sub(r"\x1b\[[0-9;]*m", "", sys.stdin.read())
hits = re.findall(r"registry\.lazycat\.cloud/[A-Za-z0-9._/@:-]+", s)
hits = [h.rstrip(".,;:)]}\x27\"") for h in hits]
print(hits[-1] if hits else "")
')"
  if [[ -z "${copied}" ]]; then
    die "未能从 lzc-cli 输出中提取 registry.lazycat.cloud 镜像地址:\n${raw}"
  fi

  python3 - "${APPDIR}/lzc-manifest.yml" "$copied" <<'PY'
import pathlib, re, sys

path, img = pathlib.Path(sys.argv[1]), sys.argv[2]
lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
in_services = False
in_wherdr = False
replaced = 0
for idx, line in enumerate(lines):
    if re.match(r"^services:\s*$", line):
        in_services = True
        in_wherdr = False
        continue
    if in_services and re.match(r"^[^\s#]", line):
        in_services = False
        in_wherdr = False
    if in_services and re.match(r"^  wherdr:\s*$", line):
        in_wherdr = True
        continue
    if in_wherdr and re.match(r"^  [^\s#]", line):
        in_wherdr = False
    if in_wherdr:
        m = re.match(r"^(\s+image:\s*)\S+(.*)$", line)
        if m:
            lines[idx] = f"{m.group(1)}{img}{m.group(2)}\n"
            replaced += 1
if replaced != 1:
    raise RuntimeError(f"lzc-manifest.yml: 未能精确替换 services.wherdr.image (matched={replaced})")
path.write_text("".join(lines), encoding="utf-8")
PY

  [[ "$(manifest_image)" == "$copied" ]] || die "lzc-manifest.yml 回写复核失败"
  log "lzc-manifest.yml 已更新为: ${copied}"
}

find_latest_top_lpk() {
  local -a lpks=()
  local best="" best_mtime=0 f mtime
  shopt -s nullglob
  lpks=("${APPDIR}"/"${PKG_ID}"-*.lpk)
  shopt -u nullglob
  [[ "${#lpks[@]}" -gt 0 ]] || die "顶层未找到 ${PKG_ID}-*.lpk，请先执行 ./build.sh lpk"
  for f in "${lpks[@]}"; do
    mtime="$(stat -c '%Y' -- "$f")"
    if (( mtime >= best_mtime )); then
      best_mtime="$mtime"
      best="$f"
    fi
  done
  printf '%s\n' "$best"
}

build_lpk() {
  require_cmd lzc-cli
  require_cmd timeout
  local stage_old f built
  local -a old_lpks=()
  stage_old="$(mktemp -d "${APPDIR}/.lpk-prev.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf -- $(printf '%q' "$stage_old")" RETURN

  shopt -s nullglob
  old_lpks=("${APPDIR}"/"${PKG_ID}"-*.lpk)
  shopt -u nullglob
  for f in "${old_lpks[@]}"; do
    mv -f -- "$f" "${stage_old}/$(basename "$f")"
  done

  if ! (cd "${APPDIR}" && timeout -k 15 180 lzc-cli project build); then
    # 构建失败时恢复原顶层 LPK，避免丢失可回滚包
    for f in "${old_lpks[@]}"; do
      if [[ -f "${stage_old}/$(basename "$f")" ]]; then
        mv -f -- "${stage_old}/$(basename "$f")" "${APPDIR}/$(basename "$f")"
      fi
    done
    die "lzc-cli project build 失败，已恢复旧 LPK"
  fi

  if (( ${#old_lpks[@]} > 0 )); then
    mkdir -p "${APPDIR}/rollback"
    for f in "${old_lpks[@]}"; do
      if [[ -f "${stage_old}/$(basename "$f")" ]]; then
        mv -f -- "${stage_old}/$(basename "$f")" "${APPDIR}/rollback/$(basename "$f")"
        log "已归档旧 LPK: rollback/$(basename "$f")"
      fi
    done
    if [[ "$BACKUP_KEEP_COUNT" =~ ^[1-9][0-9]*$ ]]; then
      prune_rollback_dir
    fi
  fi

  built="$(find_latest_top_lpk)"
  log "LPK 构建完成: $(basename "$built")"
}

# ---------------------------------------------------------------------------
# backup / install / verify / transfer / rollback
# ---------------------------------------------------------------------------
backup_data() {
  require_ssh
  [[ "$BACKUP_KEEP_COUNT" =~ ^[1-9][0-9]*$ ]] || die "BACKUP_KEEP_COUNT 必须为正整数: ${BACKUP_KEEP_COUNT}"

  local label="${1:-}"
  if [[ -z "$label" ]]; then
    label="$(current_pkg_version)"
  fi
  if [[ ! "$label" =~ ^[0-9A-Za-z._-]+$ ]]; then
    label="unknown"
  fi
  local ts
  ts="$(date +%Y%m%d-%H%M%S)"

  log "备份微服数据目录 /lzcsys/data/appvar/${PKG_ID} (label=${label}, keep=${BACKUP_KEEP_COUNT}) ..."
  ssh_lzc_long 180 "bash -s -- $(printf '%q' "$LZC_BACKUP_DIR") $(printf '%q' "$label") $(printf '%q' "$ts") $(printf '%q' "$PKG_ID") $(printf '%q' "$BACKUP_KEEP_COUNT")" <<'EOF'
set -euo pipefail
umask 077
dir="$1"
label="$2"
ts="$3"
pkg="$4"
keep="$5"

if [ ! -d "/lzcsys/data/appvar/${pkg}" ]; then
  echo "ERROR: /lzcsys/data/appvar/${pkg} 不存在" >&2
  exit 1
fi

mkdir -p "$dir"
chmod 700 "$dir"

final="${dir}/wherdr-${label}-${ts}.tar.gz"
tmp="$(mktemp "${dir}/.wherdr-backup.XXXXXX.tmp")"
trap 'rm -f -- "$tmp"' EXIT

tar -C /lzcsys/data/appvar -czf "$tmp" "$pkg"
gzip -t "$tmp"
chmod 600 "$tmp"
mv -f -- "$tmp" "$final"

# 安全轮转：null 分隔，避免目录含空格/特殊字符
count=0
while IFS= read -r -d '' entry; do
  fpath="${entry#* }"
  count=$((count + 1))
  if [ "$count" -gt "$keep" ]; then
    rm -f -- "$fpath"
  fi
done < <(find "$dir" -maxdepth 1 -type f -name 'wherdr-*.tar.gz' -printf '%T@ %p\0' | sort -z -rn)

ls -lh -- "$final"
EOF
  log "备份完成并通过 gzip -t 校验: ${LZC_BACKUP_DIR}/wherdr-${label}-${ts}.tar.gz"
}

wait_for_wherdr_ready() {
  local expected_img="$1"   # 为空时表示回滚模式，不校验指定镜像
  local max_wait="$2"
  local deadline=$((SECONDS + max_wait))
  local step=5
  local state w_img w_st w_health w_started a_st a_health
  local unhealthy_since=0
  local q_w q_a
  printf -v q_w '%q' "${CONTAINER_PREFIX}-wherdr-1"
  printf -v q_a '%q' "${CONTAINER_PREFIX}-app-1"

  while (( SECONDS < deadline )); do
    local remaining=$((deadline - SECONDS))
    state="$(ssh_lzc "lzc-docker inspect --format '{{.Config.Image}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.State.StartedAt}}' ${q_w} 2>/dev/null || echo '|||'; \
lzc-docker inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' ${q_a} 2>/dev/null || echo '|'" 2>/dev/null || true)"
    local line1 line2
    line1="$(printf '%s\n' "$state" | sed -n '1p')"
    line2="$(printf '%s\n' "$state" | sed -n '2p')"
    IFS='|' read -r w_img w_st w_health w_started <<< "$line1"
    IFS='|' read -r a_st a_health <<< "$line2"

    local img_ok="false"
    if [[ -z "$expected_img" && -n "$w_img" ]]; then
      img_ok="true"
    elif [[ "$w_img" == "$expected_img" ]]; then
      img_ok="true"
    fi

    if [[ "$img_ok" == "true" && "$w_st" == "running" && "$w_health" == "healthy" && "$a_st" == "running" && "$a_health" == "healthy" ]]; then
      log "  [OK] wherdr (${w_img}) 与 app 均已 running/healthy"
      return 0
    fi
    if [[ "$img_ok" == "true" && "$w_health" == "unhealthy" ]]; then
      if (( unhealthy_since == 0 )); then
        unhealthy_since=$SECONDS
      elif (( SECONDS - unhealthy_since >= 60 )); then
        warn "wherdr 健康检查持续 unhealthy 超过 60s (image=${w_img})"
        return 1
      fi
    else
      unhealthy_since=0
    fi
    log "  等待容器就绪 (剩余 ${remaining}s): wherdr=${w_st:-missing}/${w_health:-missing}, app=${a_st:-missing}/${a_health:-missing}"
    sleep "$step"
  done
  return 1
}

install_lpk_file() {
  require_ssh
  local lpk="$1"
  local expected_img="$2"   # 为空时表示回滚模式
  [[ -f "$lpk" ]] || die "LPK 文件不存在: ${lpk}"

  local base remote_dir remote_lpk q_dir q_remote q_pkg install_out="" install_rc=0
  base="$(basename "$lpk")"
  printf -v q_pkg '%q' "$PKG_ID"

  # 在远端创建 0700 临时目录，避免 /tmp 符号链接竞态
  remote_dir="$(ssh_lzc "mktemp -d /tmp/wherdr-lpk.XXXXXX")" || die "无法在微服创建临时目录"
  [[ "$remote_dir" == /tmp/wherdr-lpk.* ]] || die "异常临时目录: ${remote_dir}"
  remote_lpk="${remote_dir}/${base}"
  printf -v q_dir '%q' "$remote_dir"
  printf -v q_remote '%q' "$remote_lpk"

  # shellcheck disable=SC2064
  trap "ssh_lzc \"rm -rf -- ${q_dir}\" >/dev/null 2>&1 || true" RETURN

  log "上传 LPK: ${lpk} -> ${LZC_SSH}:${remote_lpk}"
  ssh_lzc_long 180 "umask 077 && cat > ${q_remote}" < "$lpk" || die "LPK 上传失败"

  log "执行原地升级（客户端若超时，后台安装仍会继续）..."
  set +e
  install_out="$(ssh_lzc_long 200 "timeout -k 10 180 /lzcsys/bin/lpk-manager install ${q_remote}" 2>&1)"
  install_rc=$?
  set -e
  if [[ -n "$install_out" ]]; then
    log "$install_out"
  fi
  if (( install_rc != 0 )); then
    warn "lpk-manager install 返回码 ${install_rc}（常见为客户端超时），继续通过容器状态核实..."
  fi

  if wait_for_wherdr_ready "$expected_img" "$WHERDR_HEALTH_WAIT_SECONDS"; then
    return 0
  fi

  # 仅当容器并非正在拉取/启动时才补执行一次 start，避免与后台安装竞态
  local cur_st
  cur_st="$(ssh_lzc "lzc-docker inspect --format '{{.State.Status}}' $(printf '%q' "${CONTAINER_PREFIX}-wherdr-1") 2>/dev/null || echo 'missing'")"
  if [[ "$cur_st" == "exited" || "$cur_st" == "created" || "$cur_st" == "missing" ]]; then
    warn "容器当前状态为 ${cur_st}，尝试补执行一次 lpk-manager start..."
    ssh_lzc_long 140 "timeout -k 10 120 /lzcsys/bin/lpk-manager start ${q_pkg} | tail -n 5" || true
    if wait_for_wherdr_ready "$expected_img" 120; then
      return 0
    fi
  fi

  ssh_lzc "lzc-docker ps -a --filter name=$(printf '%q' "${CONTAINER_PREFIX}")" || true
  die "wherdr 未能在超时内切换就绪 (expected=${expected_img:-any})，请检查微服容器日志"
}

install_app() {
  local lpk lpk_base pkg_ver expected_img
  lpk="$(find_latest_top_lpk)"
  lpk_base="$(basename "$lpk")"
  pkg_ver="$(current_pkg_version)"
  expected_img="$(manifest_image)"

  if [[ "$lpk_base" != "${PKG_ID}-v${pkg_ver}.lpk" && "$lpk_base" != "${PKG_ID}-${pkg_ver}.lpk" ]]; then
    die "待安装 LPK (${lpk_base}) 与 package.yml 版本 (${pkg_ver}) 不一致，请先执行 ./build.sh lpk"
  fi
  [[ -n "$expected_img" ]] || die "无法从 lzc-manifest.yml 解析 services.wherdr.image"

  install_lpk_file "$lpk" "$expected_img"
  log "微服安装完成且容器 healthy"
}

verify_app() {
  require_ssh
  local expected_img expected_hc q_w q_a
  expected_img="$(manifest_image)"
  expected_hc="${HC_VERSION}"
  printf -v q_w '%q' "${CONTAINER_PREFIX}-wherdr-1"
  printf -v q_a '%q' "${CONTAINER_PREFIX}-app-1"

  log "验收懒猫微服容器状态..."
  local w_state a_state
  w_state="$(ssh_lzc "lzc-docker inspect --format '{{.Config.Image}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' ${q_w}")"
  a_state="$(ssh_lzc "lzc-docker inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' ${q_a}")"

  local w_img w_st w_health a_st a_health
  IFS='|' read -r w_img w_st w_health <<< "$w_state"
  IFS='|' read -r a_st a_health <<< "$a_state"

  [[ "$w_img" == "$expected_img" ]] || die "镜像不匹配: 运行中=${w_img}, manifest=${expected_img}"
  [[ "$w_st" == "running" && "$w_health" == "healthy" ]] || die "wherdr 容器状态异常: status=${w_st}, health=${w_health}"
  [[ "$a_st" == "running" && "$a_health" == "healthy" ]] || die "app 网关容器状态异常: status=${a_st}, health=${a_health}"
  log "  [OK] wherdr: ${w_img} (${w_st}/${w_health})"
  log "  [OK] app   : ${a_st}/${a_health}"

  local hc_out
  hc_out="$(ssh_lzc "lzc-docker exec ${q_w} /usr/local/bin/hc --version")"
  python3 - "$hc_out" "$expected_hc" <<'PY' || die "herdr-core 版本不匹配: 运行中='${hc_out}', 期望='${expected_hc}'"
import re, sys
out, want = sys.argv[1], sys.argv[2]
if not re.search(rf"(?<![0-9A-Za-z.]){re.escape(want)}(?![0-9A-Za-z.])", out):
    sys.exit(1)
PY
  log "  [OK] hc    : ${hc_out}"

  ssh_lzc "lzc-docker exec ${q_w} sh -c 'curl -fsS --connect-timeout 5 --max-time 10 http://127.0.0.1:8080/api/health >/dev/null'"
  log "  [OK] /api/health 返回 2xx"

  ssh_lzc "lzc-docker exec ${q_w} setpriv --reuid=1000 --regid=1000 --clear-groups node -e 'const s=require(\"net\").createConnection(process.env.HC_SOCKET);const t=setTimeout(()=>{s.destroy();process.exit(1)},3000);const req={jsonrpc:\"2.0\",id:1,method:\"server.status\",params:{}};const chunks=[];let len=0;s.on(\"connect\",()=>s.write(JSON.stringify(req)+\"\\n\"));s.on(\"data\",d=>{len+=d.length;if(len>65536){clearTimeout(t);s.destroy();process.exit(1)}chunks.push(d);const b=Buffer.concat(chunks).toString(\"utf8\");const i=b.indexOf(\"\\n\");if(i<0)return;clearTimeout(t);s.end();try{const r=JSON.parse(b.slice(0,i));process.exit(r&&r.result&&!r.error?0:1)}catch{process.exit(1)}});s.on(\"error\",()=>process.exit(1))'"
  log "  [OK] hc JSON-RPC server.status 正常"
  log "全部验收通过"
}

transfer_to_nuc() {
  require_cmd ssh
  require_cmd sha256sum
  require_cmd timeout
  local lpk="${1:-}"
  if [[ -z "$lpk" ]]; then
    lpk="$(find_latest_top_lpk)"
  fi
  [[ -f "$lpk" ]] || die "LPK 文件不存在: ${lpk}"

  local base local_sha remote_dir_expr q_base q_tmp_name remote_sha
  base="$(basename "$lpk")"
  local_sha="$(sha256sum -- "$lpk" | awk '{print $1}')"
  printf -v q_base '%q' "$base"
  printf -v q_tmp_name '%q' ".${base}.uploading.$$"

  if [[ "$NUC_TMP_DIR" == "~/"* ]]; then
    local rel="${NUC_TMP_DIR#~/}"
    remote_dir_expr="\"\$HOME\"/$(printf '%q' "$rel")"
  elif [[ "$NUC_TMP_DIR" == "~" ]]; then
    remote_dir_expr="\"\$HOME\""
  else
    remote_dir_expr="$(printf '%q' "$NUC_TMP_DIR")"
  fi

  log "确保 ${NUC_SSH}:${NUC_TMP_DIR} 目录存在并原子上传 ${base} ..."
  remote_sha="$(ssh_nuc "set -euo pipefail
mkdir -p ${remote_dir_expr}
tmp=${remote_dir_expr}/${q_tmp_name}
trap 'rm -f -- \"\$tmp\"' EXIT
cat > \"\$tmp\"
got=\$(sha256sum -- \"\$tmp\" | awk '{print \$1}')
if [ \"\$got\" != $(printf '%q' "$local_sha") ]; then
  echo \"ERROR: SHA256 mismatch: got=\$got\" >&2
  exit 1
fi
mv -f -- \"\$tmp\" ${remote_dir_expr}/${q_base}
printf '%s\n' \"\$got\"" < "$lpk")"

  [[ "$remote_sha" == "$local_sha" ]] || die "nuc LPK SHA256 校验失败: local=${local_sha}, remote=${remote_sha}"
  log "  [OK] 已上传并校验: ${NUC_SSH}:${NUC_TMP_DIR%/}/${base} (sha256: ${local_sha:0:12}...)"
}

rollback_app() {
  local target="${1:-}"
  local auto_yes="${2:-}"
  [[ -n "$target" ]] || die "用法: $0 rollback <版本|lpk路径> [--yes]"
  [[ -z "$auto_yes" || "$auto_yes" == "--yes" ]] || die "未知参数: ${auto_yes}（仅支持 --yes）"

  local lpk=""
  if [[ -f "$target" ]]; then
    lpk="$target"
  else
    local ver="${target#v}"
    for cand in \
      "${APPDIR}/rollback/${PKG_ID}-v${ver}.lpk" \
      "${APPDIR}/rollback/${PKG_ID}-${ver}.lpk" \
      "${APPDIR}/${PKG_ID}-v${ver}.lpk" \
      "${APPDIR}/${PKG_ID}-${ver}.lpk"; do
      if [[ -f "$cand" ]]; then
        lpk="$cand"
        break
      fi
    done
  fi
  [[ -n "$lpk" && -f "$lpk" ]] || die "未找到回滚 LPK: ${target}"

  if [[ "$auto_yes" != "--yes" ]]; then
    read -r -p "确认将微服 ${PKG_ID} 回滚至 $(basename "$lpk")? [y/N] " ans
    [[ "$ans" == "y" || "$ans" == "Y" ]] || die "已取消回滚"
  fi

  install_lpk_file "$lpk" ""
  log "回滚完成且容器已 healthy: $(basename "$lpk")"
}

upgrade_all() {
  local target_wherdr="${1:-}"
  local target_hc="${2:-}"
  local cur_pkg
  cur_pkg="$(current_pkg_version)"

  if [[ -z "$target_wherdr" ]]; then
    local info w_upd h_upd
    info="$(check_updates --json)"
    w_upd="$(printf '%s' "$info" | jq -r '.wherdr_update_available')"
    if [[ "$w_upd" != "true" ]]; then
      log "当前无更高正式版 wherdr Release，跳过升级"
      return 0
    fi
    target_wherdr="$(printf '%s' "$info" | jq -r '.latest_wherdr_tag')"
    if [[ -z "$target_hc" ]]; then
      h_upd="$(printf '%s' "$info" | jq -r '.hc_update_available')"
      if [[ "$h_upd" == "true" ]]; then
        target_hc="$(printf '%s' "$info" | jq -r '.latest_hc_version')"
      fi
    fi
  fi

  # 先备份升级前数据，确保备份文件名标记的是旧版本
  backup_data "$cur_pkg"
  bump_versions "$target_wherdr" "$target_hc"

  # 清理调用者可能传入的版本覆盖，确保后续子步骤读取刚更新的 DEFAULT_*
  env -u WHERDR_VERSION -u HC_VERSION -u IMAGE_TAG "$0" image
  env -u WHERDR_VERSION -u HC_VERSION -u IMAGE_TAG "$0" copy
  env -u WHERDR_VERSION -u HC_VERSION -u IMAGE_TAG "$0" lpk
  env -u WHERDR_VERSION -u HC_VERSION -u IMAGE_TAG "$0" install
  env -u WHERDR_VERSION -u HC_VERSION -u IMAGE_TAG "$0" verify
  env -u WHERDR_VERSION -u HC_VERSION -u IMAGE_TAG "$0" transfer
}

cmd="${1:-lpk}"
shift || true

case "$cmd" in
  check)    check_updates "$@" ;;
  bump)     bump_versions "$@" ;;
  image)    build_image ;;
  copy)     copy_image ;;
  lpk)      build_lpk ;;
  backup)   backup_data "$@" ;;
  install)  install_app ;;
  verify)   verify_app ;;
  transfer) transfer_to_nuc "$@" ;;
  rollback) rollback_app "$@" ;;
  upgrade)  upgrade_all "$@" ;;
  *)
    cat >&2 <<EOF
用法: $0 <子命令> [参数]
  check [--json]                  检查 wherdr 与 herdr-core 最新版本
  bump <wherdr_ver> [hc_ver]      更新版本配置
  image                           构建并推送 Docker 镜像
  copy                            同步镜像至懒猫 registry 并更新 lzc-manifest.yml
  lpk                             归档旧 LPK 并构建新 .lpk
  backup [标签]                   备份微服数据目录（/lzcsys/data/appvar/${PKG_ID}）
  install                         上传并原地升级到懒猫微服
  verify                          验收容器镜像、健康检查、/api/health 与 hc JSON-RPC
  transfer [lpk路径]              原子上传 LPK 到 ${NUC_SSH}:${NUC_TMP_DIR}/ 并校验 SHA256
  rollback <版本|lpk路径> [--yes] 回滚微服至历史 LPK
  upgrade [wherdr_ver] [hc_ver]   手动一键执行完整升级流程
EOF
    exit 1
    ;;
esac
