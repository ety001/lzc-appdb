#!/usr/bin/env bash
# wherdr 每日定时自动检查与升级脚本（供系统 cron 调用）
#
# 功能：
#   1. 基于 origin/master 检查 afloury/wherdr 最新正式版 Release，并同步检测 herdr-core 最新版
#   2. 若有新正式版 Release（且尚无同版本未合并 PR / 远端分支）：
#      - 在私有 0700 worktree 中执行 backup -> bump -> image -> copy -> lpk -> install -> verify -> transfer (nuc:~/TMP)
#      - 将构建出的 .lpk 原子同步到本地主目录（旧包归档至 rollback/，均已 gitignore）
#      - 提交版本更新到新分支并创建 GitHub PR（不直接 push master）
#      - 发送 Telegram 通知（含变更摘要、PR 链接、nuc LPK 路径、上架商店提醒）
#   3. 任一步骤失败时清理临时 worktree/未推送本地分支并发送 Telegram 告警
#
# 用法：
#   ./auto-upgrade.sh                # 正常检查与自动升级（cron 使用）
#   ./auto-upgrade.sh --dry-run      # 只检查并打印计划，不做任何修改或通知
#   ./auto-upgrade.sh --notify-test  # 发送一条 Telegram 测试消息
set -euo pipefail
umask 077

: "${HOME:?HOME environment variable must be set}"
export PATH="${HOME}/.local/share/pnpm/bin:${HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

for _cmd in git gh jq flock python3 ssh docker lzc-cli curl; do
  command -v "$_cmd" >/dev/null 2>&1 || {
    echo "ERROR: 缺少依赖命令: ${_cmd}" >&2
    exit 1
  }
done
unset _cmd

APPDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "${APPDIR}" rev-parse --show-toplevel)"
PKG_ID="ink.akawa.ety001.wherdr"

# 保留调用者显式传入的环境变量优先级
ENV_OVERRIDE_KEYS=(
  WHERDR_AUTO_STATE_DIR
  TELEGRAM_ENV_FILE
  TELEGRAM_CHAT_ID
  TELEGRAM_THREAD_ID
  NUC_SSH
  NUC_TMP_DIR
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
  echo "ERROR: 拒绝加载符号链接配置文件: ${APPDIR}/.env.local" >&2
  exit 1
fi

for _k in "${!CALLER_ENV_OVERRIDES[@]}"; do
  printf -v "$_k" '%s' "${CALLER_ENV_OVERRIDES[$_k]}"
done
unset _k CALLER_ENV_OVERRIDES

STATE_DIR="${WHERDR_AUTO_STATE_DIR:-${HOME}/.local/state/wherdr-auto-upgrade}"
LOG_DIR="${STATE_DIR}/logs"
WT_ROOT="${STATE_DIR}/worktrees"
LOCK_FILE="${STATE_DIR}/auto-upgrade.lock"
TELEGRAM_ENV_FILE="${TELEGRAM_ENV_FILE:-${HOME}/.hermes/.env}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
TELEGRAM_THREAD_ID="${TELEGRAM_THREAD_ID:-}"
NUC_SSH="${NUC_SSH:-nuc}"
NUC_TMP_DIR="${NUC_TMP_DIR:-~/TMP}"

DRY_RUN="false"
NOTIFY_TEST="false"

while (( $# > 0 )); do
  case "$1" in
    --dry-run)     DRY_RUN="true" ;;
    --notify-test) NOTIFY_TEST="true" ;;
    *)
      echo "未知参数: $1（支持 --dry-run | --notify-test）" >&2
      exit 1
      ;;
  esac
  shift
done

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { printf '[%s] %s\n' "$(ts)" "$*"; }

# 通过 stdin 传文本并使用 Python urllib 发送 Telegram：
# - 避免 token 出现在 curl 报错或 /proc/<pid>/cmdline 中
# - 按 Telegram UTF-16 code unit 上限安全分片（阈值 3900）
# - 对 HTTP 429/5xx 做轻量重试
send_tg() {
  local text="$1"
  local msg_file
  msg_file="$(mktemp)"
  chmod 600 "$msg_file"
  printf '%s' "$text" > "$msg_file"
  local rc=0
  python3 - "$TELEGRAM_ENV_FILE" "$TELEGRAM_CHAT_ID" "$TELEGRAM_THREAD_ID" "$msg_file" <<'PY' || rc=$?
import json, os, sys, time, urllib.error, urllib.request

env_file, chat_id, thread_id, msg_file = sys.argv[1:5]
with open(msg_file, encoding="utf-8") as mf:
    text = mf.read()

token = os.environ.get("TELEGRAM_BOT_TOKEN", "").strip()
if os.path.isfile(env_file):
    with open(env_file, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k, v = k.strip(), v.strip().strip('"').strip("'")
            if k == "TELEGRAM_BOT_TOKEN" and not token:
                token = v
            elif k == "TELEGRAM_HOME_CHANNEL" and not chat_id:
                chat_id = v

if not token or not chat_id:
    print("ERROR: TELEGRAM_BOT_TOKEN 或目标 chat_id 未配置", file=sys.stderr)
    sys.exit(1)

parsed_thread = None
if thread_id:
    try:
        parsed_thread = int(thread_id)
    except ValueError:
        print(f"ERROR: invalid TELEGRAM_THREAD_ID: {thread_id!r}", file=sys.stderr)
        sys.exit(1)

def utf16_len(s: str) -> int:
    return len(s.encode("utf-16-le")) // 2

MAX_U16 = 3900
chunks = []
buf = []
cur_len = 0
for line in text.splitlines(keepends=True):
    ll = utf16_len(line)
    if cur_len + ll <= MAX_U16:
        buf.append(line)
        cur_len += ll
        continue
    if buf:
        chunks.append("".join(buf).rstrip("\n"))
        buf = []
        cur_len = 0
    while utf16_len(line) > MAX_U16:
        # 逐字符切分超长单行（不劈开代理对）
        acc = []
        acc_len = 0
        pos = 0
        while pos < len(line):
            cl = utf16_len(line[pos])
            if acc_len + cl > MAX_U16:
                break
            acc.append(line[pos])
            acc_len += cl
            pos += 1
        chunks.append("".join(acc))
        line = line[pos:]
    if line:
        buf.append(line)
        cur_len = utf16_len(line)
if buf:
    chunks.append("".join(buf).rstrip("\n"))
chunks = [c for c in chunks if c]

url = f"https://api.telegram.org/bot{token}/sendMessage"
for idx, chunk in enumerate(chunks, 1):
    payload = {
        "chat_id": chat_id,
        "text": chunk,
        "disable_web_page_preview": True,
    }
    if parsed_thread is not None:
        payload["message_thread_id"] = parsed_thread
    body_bytes = json.dumps(payload).encode("utf-8")
    for attempt in range(3):
        req = urllib.request.Request(
            url,
            data=body_bytes,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = json.loads(resp.read().decode("utf-8"))
                if not body.get("ok"):
                    print(f"ERROR: Telegram API ok=false (chunk {idx})", file=sys.stderr)
                    sys.exit(1)
                break
        except urllib.error.HTTPError as e:
            if (e.code == 429 or e.code >= 500) and attempt < 2:
                time.sleep(2 ** (attempt + 1))
                continue
            print(f"ERROR: Telegram HTTP {e.code} (chunk {idx})", file=sys.stderr)
            sys.exit(1)
        except Exception as e:
            if attempt < 2:
                time.sleep(2 ** (attempt + 1))
                continue
            print(f"ERROR: Telegram send failed ({type(e).__name__}, chunk {idx})", file=sys.stderr)
            sys.exit(1)
PY
  rm -f -- "$msg_file"
  return "$rc"
}

if [[ "$NOTIFY_TEST" == "true" ]]; then
  send_tg "[wherdr-auto-upgrade] Telegram 通知测试成功（$(ts)）"
  log "Telegram 测试消息已发送"
  exit 0
fi

# --dry-run 不创建日志目录或清理旧日志
if [[ "$DRY_RUN" != "true" ]]; then
  mkdir -p "${LOG_DIR}" "${WT_ROOT}"
  chmod 700 "${STATE_DIR}" "${LOG_DIR}" "${WT_ROOT}"
  LOG_FILE="${LOG_DIR}/upgrade-$(date +%Y-%m-%d).log"

  exec 9>"${LOCK_FILE}"
  if ! flock -n 9; then
    log "已有 auto-upgrade 实例在运行，跳过本次执行"
    exit 0
  fi

  find "${LOG_DIR}" -maxdepth 1 -name 'upgrade-*.log' -mtime +30 -delete 2>/dev/null || true
  exec >>"${LOG_FILE}" 2>&1
else
  mkdir -p "${WT_ROOT}"
  chmod 700 "${WT_ROOT}"
  LOG_FILE=""
fi

WT_PARENT=""
WT_DIR=""
PR_BODY_FILE=""
STEP="init"
TARGET_TAG=""
BRANCH_NAME=""
BRANCH_CREATED="false"
BRANCH_PUSHED="false"
DEPLOYED="false"

cleanup() {
  local rc=$?
  if [[ -n "$PR_BODY_FILE" && -f "$PR_BODY_FILE" ]]; then
    rm -f -- "$PR_BODY_FILE"
  fi
  if [[ -n "$WT_DIR" && -d "$WT_DIR" ]]; then
    git -C "${REPO_ROOT}" worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
  fi
  git -C "${REPO_ROOT}" worktree prune >/dev/null 2>&1 || true
  if [[ -n "$WT_PARENT" && -d "$WT_PARENT" ]]; then
    rm -rf -- "$WT_PARENT"
  fi
  # 失败且分支尚未推送时删除本地残留分支，避免阻塞次日任务
  if [[ "$BRANCH_CREATED" == "true" && "$BRANCH_PUSHED" != "true" && -n "$BRANCH_NAME" ]]; then
    git -C "${REPO_ROOT}" branch -D "$BRANCH_NAME" >/dev/null 2>&1 || true
  fi

  if (( rc != 0 )) && [[ "$DRY_RUN" != "true" ]]; then
    local tail_msg=""
    if [[ -n "$LOG_FILE" && -f "$LOG_FILE" ]]; then
      tail_msg="$(tail -n 15 "$LOG_FILE" | tail -c 2500 || true)"
    fi
    if [[ "$DEPLOYED" == "true" ]]; then
      send_tg "[wherdr 自动升级后置步骤告警]
版本 ${TARGET_TAG:-未知} 已部署到懒猫微服，但后续步骤 (${STEP}) 失败，请排查。
日志文件: ${LOG_FILE}

最近日志:
${tail_msg}" || true
    else
      send_tg "[wherdr 自动升级失败]
目标版本: ${TARGET_TAG:-未知}
失败步骤: ${STEP}
日志文件: ${LOG_FILE}

最近日志:
${tail_msg}" || true
    fi
  fi
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

log "========== 开始检查 wherdr 更新 (dry_run=${DRY_RUN}) =========="

STEP="git-fetch"
GIT_TERMINAL_PROMPT=0 timeout 60 git -C "${REPO_ROOT}" fetch --quiet origin master 9>&-
git -C "${REPO_ROOT}" worktree prune >/dev/null 2>&1 9>&- || true

STEP="parse-repo-slug"
ORIGIN_URL="$(git -C "${REPO_ROOT}" remote get-url origin)"
GH_REPO_SLUG="$(printf '%s' "$ORIGIN_URL" | sed -nE 's#^(ssh://)?([^@]+@)?github\.com[:/]([^/]+/[^/]+?)(\.git)?/?$#\3#p')"
[[ -n "$GH_REPO_SLUG" ]] || {
  echo "ERROR: 无法从 origin URL 解析 GitHub 仓库名: ${ORIGIN_URL}" >&2
  exit 1
}

# 创建私有 0700 worktree（无 /tmp TOCTOU 竞态）
STEP="create-check-worktree"
WT_PARENT="$(mktemp -d "${WT_ROOT}/run.XXXXXX")"
WT_DIR="${WT_PARENT}/repo"
git -C "${REPO_ROOT}" worktree add --quiet --detach "$WT_DIR" origin/master 9>&-
if [[ -f "${APPDIR}/.env.local" ]]; then
  install -m 600 -- "${APPDIR}/.env.local" "${WT_DIR}/wherdr/.env.local"
fi

STEP="check-updates"
CHECK_JSON="$("${WT_DIR}/wherdr/build.sh" check --json 9>&-)"

CUR_PKG="$(printf '%s' "$CHECK_JSON" | jq -r '.current_pkg_version // empty')"
CUR_HC="$(printf '%s' "$CHECK_JSON" | jq -r '.current_hc_version // empty')"
NEW_TAG="$(printf '%s' "$CHECK_JSON" | jq -r '.latest_wherdr_tag // empty')"
NEW_URL="$(printf '%s' "$CHECK_JSON" | jq -r '.latest_wherdr_url // empty')"
NEW_PUB="$(printf '%s' "$CHECK_JSON" | jq -r '.latest_wherdr_published_at // empty')"
NEW_NOTES="$(printf '%s' "$CHECK_JSON" | jq -r '.latest_wherdr_notes // ""')"
W_UPD="$(printf '%s' "$CHECK_JSON" | jq -r 'if .wherdr_update_available == true then "true" elif .wherdr_update_available == false then "false" else "invalid" end')"
NEW_HC="$(printf '%s' "$CHECK_JSON" | jq -r '.latest_hc_version // empty')"
NEW_HC_NOTES="$(printf '%s' "$CHECK_JSON" | jq -r '.latest_hc_notes // ""')"
H_UPD="$(printf '%s' "$CHECK_JSON" | jq -r 'if .hc_update_available == true then "true" elif .hc_update_available == false then "false" else "invalid" end')"

[[ "$W_UPD" == "true" || "$W_UPD" == "false" ]] || { echo "ERROR: invalid wherdr_update_available in check JSON" >&2; exit 1; }
[[ "$H_UPD" == "true" || "$H_UPD" == "false" ]] || { echo "ERROR: invalid hc_update_available in check JSON" >&2; exit 1; }
[[ -n "$CUR_PKG" && -n "$CUR_HC" && -n "$NEW_TAG" && -n "$NEW_HC" ]] || { echo "ERROR: incomplete check JSON" >&2; exit 1; }

# 二次校验版本字符集，防止异常字符流入分支名/git/gh
TAG_RE='^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$'
[[ "$NEW_TAG" =~ $TAG_RE ]] || { echo "ERROR: unsafe NEW_TAG: ${NEW_TAG}" >&2; exit 1; }
[[ "$NEW_HC" =~ $TAG_RE ]] || { echo "ERROR: unsafe NEW_HC: ${NEW_HC}" >&2; exit 1; }

log "wherdr: current=${CUR_PKG}, latest=${NEW_TAG} (update=${W_UPD})"
log "herdr-core: current=${CUR_HC}, latest=${NEW_HC} (update=${H_UPD})"

if [[ "$W_UPD" != "true" ]]; then
  if [[ "$H_UPD" == "true" ]]; then
    log "herdr-core 有新版本 ${NEW_HC}（当前 ${CUR_HC}），但 wherdr 暂无新正式版 Release；将在下次 wherdr 升级时一并更新"
  fi
  log "无需升级，结束"
  exit 0
fi

TARGET_TAG="$NEW_TAG"
TARGET_HC="$CUR_HC"
BRANCH_NAME="chore/wherdr-upgrade-${NEW_TAG}"
if [[ "$H_UPD" == "true" ]]; then
  TARGET_HC="$NEW_HC"
  BRANCH_NAME="chore/wherdr-upgrade-${NEW_TAG}-hc${NEW_HC}"
fi

# 检查同版本未合并 PR（失败时必须终止，避免重复构建/部署/开 PR）
STEP="check-existing-pr"
PR_LIST_JSON="$(timeout 30 gh pr list --repo "$GH_REPO_SLUG" --state open --json headRefName,url 9>&-)"
EXISTING_PR="$(printf '%s' "$PR_LIST_JSON" | python3 -c '
import json, re, sys
tag = sys.argv[1]
pat = re.compile(rf"^chore/wherdr-upgrade-{re.escape(tag)}(-hc.*)?$")
for pr in json.load(sys.stdin):
    if pat.match(pr.get("headRefName", "")):
        print(pr.get("url", ""))
        break
' "$NEW_TAG")"
if [[ -n "$EXISTING_PR" ]]; then
  log "已存在同版本未合并 PR: ${EXISTING_PR}，跳过重复升级"
  exit 0
fi

# 同时检查远端是否已存在同名分支（防止先前 PR 失败后覆盖或反复撞分支）
REMOTE_BRANCH="$(GIT_TERMINAL_PROMPT=0 timeout 30 git -C "${REPO_ROOT}" ls-remote --heads origin "$BRANCH_NAME" 9>&- || true)"
if [[ -n "$REMOTE_BRANCH" ]]; then
  log "远端已存在分支 ${BRANCH_NAME}，跳过重复升级（请检查是否需要手动开 PR 或删除旧分支）"
  exit 0
fi

if [[ "$DRY_RUN" == "true" ]]; then
  log "[DRY-RUN] 计划执行升级: wherdr ${CUR_PKG} -> ${NEW_TAG}, herdr-core ${CUR_HC} -> ${TARGET_HC}"
  log "[DRY-RUN] 计划分支/PR: ${BRANCH_NAME}"
  log "[DRY-RUN] 计划流程: backup -> bump -> image -> copy -> lpk -> install -> verify -> transfer(${NUC_SSH}:${NUC_TMP_DIR}) -> PR -> Telegram"
  exit 0
fi

STEP="checkout-branch"
git -C "$WT_DIR" checkout -b "$BRANCH_NAME" >/dev/null 9>&-
BRANCH_CREATED="true"

# 先备份旧版本数据，确保备份文件名标记升级前版本
STEP="backup"
"${WT_DIR}/wherdr/build.sh" backup "$CUR_PKG" 9>&-

STEP="bump"
"${WT_DIR}/wherdr/build.sh" bump "$NEW_TAG" "$TARGET_HC" 9>&-

STEP="image"
"${WT_DIR}/wherdr/build.sh" image 9>&-

STEP="copy"
"${WT_DIR}/wherdr/build.sh" copy 9>&-

STEP="lpk"
"${WT_DIR}/wherdr/build.sh" lpk 9>&-

shopt -s nullglob
built_arr=("${WT_DIR}/wherdr/${PKG_ID}"-*.lpk)
shopt -u nullglob
(( ${#built_arr[@]} > 0 )) || { echo "ERROR: 未找到新构建的 LPK" >&2; exit 1; }
BUILT_LPK="${built_arr[0]}"
LPK_BASE="$(basename "$BUILT_LPK")"

STEP="install"
"${WT_DIR}/wherdr/build.sh" install 9>&-
DEPLOYED="true"

# 立刻原子同步一份到本地主目录（即使后续 verify/transfer 失败也保留新包供排查）
mkdir -p "${APPDIR}/rollback"
shopt -s nullglob
for old in "${APPDIR}/${PKG_ID}"-*.lpk; do
  if [[ "$(basename "$old")" != "$LPK_BASE" ]]; then
    mv -f -- "$old" "${APPDIR}/rollback/$(basename "$old")"
  fi
done
shopt -u nullglob
cp -f -- "$BUILT_LPK" "${APPDIR}/.${LPK_BASE}.tmp.$$"
mv -f -- "${APPDIR}/.${LPK_BASE}.tmp.$$" "${APPDIR}/${LPK_BASE}"

STEP="verify"
"${WT_DIR}/wherdr/build.sh" verify 9>&-

STEP="transfer-nuc"
"${WT_DIR}/wherdr/build.sh" transfer "$BUILT_LPK" 9>&-

# 提交版本变动并开 PR
STEP="git-pr"
PR_URL=""
PR_NOTE=""
PR_BODY_FILE="$(mktemp "${WT_PARENT}/pr-body.XXXXXX")"
{
  printf '## 变更摘要\n\n'
  printf -- '- **wherdr**: `%s` -> `%s`（%s）\n' "$CUR_PKG" "$NEW_TAG" "$NEW_URL"
  if [[ "$H_UPD" == "true" ]]; then
    printf -- '- **herdr-core**: `%s` -> `%s`\n' "$CUR_HC" "$TARGET_HC"
  else
    printf -- '- **herdr-core**: 保持 `%s`\n' "$CUR_HC"
  fi
  printf -- '- **LPK 包**: `%s`（已 gitignore，已上传至 `%s:%s/%s`）\n' "$LPK_BASE" "$NUC_SSH" "${NUC_TMP_DIR%/}" "$LPK_BASE"
  printf -- '- **懒猫微服**: 已原地升级并通过 `verify` 验收\n\n'
  printf '## wherdr Release Notes (%s)\n\n%s\n' "$NEW_TAG" "${NEW_NOTES:-（无说明）}"
  if [[ "$H_UPD" == "true" && -n "$NEW_HC_NOTES" ]]; then
    printf '\n## herdr-core Release Notes (%s)\n\n%s\n' "$TARGET_HC" "$NEW_HC_NOTES"
  fi
} > "$PR_BODY_FILE"

COMMIT_MSG="chore(wherdr): upgrade ${CUR_PKG} -> ${NEW_TAG}"
if [[ "$H_UPD" == "true" ]]; then
  COMMIT_MSG="${COMMIT_MSG} (herdr-core ${CUR_HC} -> ${TARGET_HC})"
fi

set +e
git -C "$WT_DIR" add wherdr/build.sh wherdr/docker/Dockerfile wherdr/package.yml wherdr/lzc-manifest.yml wherdr/README.md 9>&- \
  && git -C "$WT_DIR" commit -m "$COMMIT_MSG" 9>&- \
  && GIT_TERMINAL_PROMPT=0 timeout 60 git -C "$WT_DIR" push -u origin "$BRANCH_NAME" 9>&-
PR_PUSH_RC=$?
if (( PR_PUSH_RC == 0 )); then
  BRANCH_PUSHED="true"
  PR_URL="$(timeout 30 gh pr create --repo "$GH_REPO_SLUG" --base master --head "$BRANCH_NAME" --title "$COMMIT_MSG" --body-file "$PR_BODY_FILE" 2>&1 9>&-)"
  PR_CREATE_RC=$?
  if (( PR_CREATE_RC != 0 )); then
    PR_NOTE="PR 创建失败（分支 ${BRANCH_NAME} 已推送，请手动开 PR）: ${PR_URL}"
    PR_URL=""
  fi
else
  PR_NOTE="分支推送/提交失败（请手动提交版本变动，分支 ${BRANCH_NAME}）"
fi
set -e
rm -f -- "$PR_BODY_FILE"
PR_BODY_FILE=""

# 发送 Telegram 成功通知
STEP="telegram-notify"
HC_LINE="herdr-core: 保持 ${CUR_HC}"
if [[ "$H_UPD" == "true" ]]; then
  HC_LINE="herdr-core: ${CUR_HC} -> ${TARGET_HC}"
fi

PR_LINE=""
if [[ -n "$PR_URL" ]]; then
  PR_LINE="PR: ${PR_URL}"
elif [[ -n "$PR_NOTE" ]]; then
  PR_LINE="Git: ${PR_NOTE}"
fi

NOTES_PREVIEW="$NEW_NOTES"
if (( ${#NOTES_PREVIEW} > 2200 )); then
  NOTES_PREVIEW="${NOTES_PREVIEW:0:2200}
...（内容过长已截断，完整说明见 Release 链接）"
fi

TG_MSG="✅ wherdr 已自动升级并部署到懒猫微服，可以发布到懒猫应用商店了！

版本: ${CUR_PKG} -> ${NEW_TAG} (${NEW_PUB})
${HC_LINE}
LPK 已传到: ${NUC_SSH}:${NUC_TMP_DIR%/}/${LPK_BASE}
Release: ${NEW_URL}
${PR_LINE}

【本次版本变动】
${NOTES_PREVIEW:-（上游未提供 Release Notes）}"

if [[ "$H_UPD" == "true" && -n "$NEW_HC_NOTES" ]]; then
  HC_PREVIEW="$NEW_HC_NOTES"
  if (( ${#HC_PREVIEW} > 800 )); then
    HC_PREVIEW="${HC_PREVIEW:0:800}
...（已截断）"
  fi
  TG_MSG="${TG_MSG}

【herdr-core ${TARGET_HC} 变动】
${HC_PREVIEW}"
fi

send_tg "$TG_MSG"
log "升级完成并已发送 Telegram 通知: ${NEW_TAG} -> ${LPK_BASE}"
