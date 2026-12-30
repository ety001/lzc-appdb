# wherdr 升级与自动化运维手册

覆盖**手动升级**与**每日 03:00 自动检查升级（cron + 懒猫微服部署 + nuc 传包 + PR + Telegram 通知）**。

## 前置配置（仅首次）

```bash
cd wherdr
cp .env.local.example .env.local
chmod 600 .env.local
# 编辑 .env.local，确认 LZC_SSH=root@<microserver-ip>
```

- 仓库根 [.gitignore](../.gitignore) 忽略 `*/**/*.lpk` 与 `*/**/*.bak`；
- [wherdr/.gitignore](.gitignore) 忽略 `.env.local`、`*.lpk`、`*.bak` 与 `rollback/`。

> **启用 cron 前前提**：`auto-upgrade.sh` 会在临时 worktree 中执行 `origin/master` 的 `wherdr/build.sh`。请先将包含本脚本更新的 PR 合并到 `master`，再启用 crontab 任务。

---

## 自动升级机制（cron）

入口脚本：`./auto-upgrade.sh`

```cron
0 3 * * * /home/ety001/workspace/lzc-appdb/wherdr/auto-upgrade.sh
```

执行流程：

1. `umask 077` + `flock` 防重入（子进程关闭 FD 9 防止锁泄漏），日志写入 `~/.local/state/wherdr-auto-upgrade/logs/upgrade-YYYY-MM-DD.log`（自动保留 30 天）。
2. `git fetch origin master` 后在 `~/.local/state/wherdr-auto-upgrade/worktrees/`（`0700`）创建临时 `git worktree`（**不改动主工作区**）。
3. 调用 `./build.sh check --json`：
   - `wherdr`：查询 `afloury/wherdr` GitHub 最新**正式版** Release（排除 draft/prerelease；若 GitHub 返回 draft/prerelease 则报错告警），按严格 SemVer 2.0 比较（`v3.2.5` > `3.2.5-dev.98d88e9` > `v3.2.4`）。
   - `herdr-core`：查询官方 `https://releases.herdr.dev/core/latest.json`（校验 `targets.linux-x86_64` 的 `https://` URL 与 64 位十六进制 SHA256；若 `PLATFORMS` 含 `arm64` 同步校验 `linux-aarch64`）。
4. 若 `wherdr` 无更高正式版，静默退出（若 `herdr-core` 有新版仅记录日志，待下次 `wherdr` 升级一并更新，避免给 `package.yml` 加预发布后缀触发商店降级）。
5. 若有新正式版，先检查是否已有同版本未合并 PR（匹配 `chore/wherdr-upgrade-<tag>(-hc*)?`）或同名远端分支；`gh` 查询失败时会直接中止并告警，避免重复部署。
6. 依次执行：
   `backup`（使用升级前版本号命名，`0600` 权限，保留最近 10 份）→ `bump` → `image` → `copy` → `lpk` → `install` → 原子同步 `.lpk` 至本地 `wherdr/`（旧包归档至 `rollback/`）→ `verify` → `transfer`（原子上传至 `nuc:~/TMP/` 并校验 SHA256）。
7. 仅提交 tracked 的版本/清单文件到新分支并创建 GitHub PR（**不直接 push `master`**）。若中途失败且分支未推送，自动删除本地残留分支。
8. 通过 Telegram（`$HOME/.hermes/.env` 的 `TELEGRAM_BOT_TOKEN` + `TELEGRAM_HOME_CHANNEL`）发送私聊通知（按 UTF-16 code unit 自动分片并带 429/5xx 重试），包含新旧版本、`nuc:~/TMP/` LPK 路径、上架懒猫应用商店提醒、PR 链接与 Release Notes；任一步失败也会发 TG 告警。

常用调试命令：

```bash
./auto-upgrade.sh --dry-run       # 只检查不修改（不创建日志目录）
./auto-upgrade.sh --notify-test   # 测试 Telegram 推送
```

---

## 手动升级与子命令速查

| 子命令 | 作用 |
| --- | --- |
| `./build.sh check [--json]` | 检查 `wherdr` 与 `herdr-core` 最新版本 |
| `./build.sh bump <wherdr_ver> [hc_ver]` | 更新 `build.sh` / `Dockerfile` / `package.yml` / `README.md` |
| `./build.sh image` | 构建并推送 `ety001/wherdr:<tag>` 到 Docker Hub |
| `./build.sh copy` | 调用 `lzc-cli appstore copy-image` 同步懒猫源并回写 `services.wherdr.image` |
| `./build.sh lpk` | 归档旧 LPK（构建失败时自动恢复）并构建新 `.lpk` |
| `./build.sh backup [标签]` | 备份 `/lzcsys/data/appvar/ink.akawa.ety001.wherdr`（`0600` 权限，保留最近 10 份） |
| `./build.sh install` | 通过 `0700` 临时目录上传 LPK 并用 `lpk-manager install` 原地升级 |
| `./build.sh verify` | 验收容器镜像、`healthy`、`/api/health`、`hc --version` 与 `hc` JSON-RPC |
| `./build.sh transfer [lpk路径]` | 原子上传 LPK 到 `nuc:~/TMP/` 并校验 SHA256 |
| `./build.sh rollback <版本\|lpk路径> [--yes]` | 从 `rollback/` 回滚微服至历史 LPK 并等待 healthy |
| `./build.sh upgrade [wherdr_ver] [hc_ver]` | 手动一键执行完整升级流程 |

> **说明**：`./build.sh bump` 仅支持正式 SemVer Release 标签；当前若仍处于快照提交（如 `3.2.5-dev.98d88e9`），请在首个正式 Release 升级后再使用 `bump` 单独更新 `herdr-core`。

## 回滚

```bash
# 查看历史包
ls -lh rollback/

# 回滚微服至指定版本（注意：不自动回滚 Git 文件与 lzc-manifest.yml）
./build.sh rollback 3.2.5
```
