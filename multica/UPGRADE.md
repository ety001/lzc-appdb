# Multica 常规版本升级手册

以后升级 Multica 只需按本文档并调用本目录的 `./build.sh` 子命令操作。覆盖**服务端（懒猫微服 LPK）**与**本地 Runtime（CLI + daemon）**的双端锁步升级。

## 前置配置（仅首次）

复制环境变量模板并填入本机微服 SSH 目标（`.env.local` 已被 `multica/.gitignore` 忽略，不会入库）：

```bash
cd multica
cp .env.local.example .env.local
# 编辑 .env.local，设置 LZC_SSH=root@<microserver-ip>
```

可选环境变量（可在 `.env.local` 或命令行传入）：

- `LZC_SSH`：懒猫微服 SSH 连接目标（必填，用于远端操作）
- `LZC_BACKUP_DIR`：远端 PostgreSQL 备份目录，默认 `/lzcsys/data/multica-pg-backup`
- `MULTICA_APP_URL` / `MULTICA_SERVER_URL`：`verify` 探测的 Web / API 地址；未设置时自动从 `~/.multica/config.json` 读取
- `MULTICA_CLI_BIN`：本地 CLI 路径，默认 `/usr/local/bin/multica`
- `MULTICA_DAEMON_LOG`：本地 daemon 日志路径，默认 `~/.multica/daemon.log`
- `MULTICA_HEALTH_WAIT_SECONDS`：`install` 等待 `backend` 健康检查就绪的超时秒数，默认 `300`

> 优先级：命令行显式传入的环境变量高于 `.env.local` 中的同名配置。

---

## 标准常规升级速查（6 步闭环）

在 `multica/` 目录下按顺序执行：

```bash
# 1. 预检最新稳定版（也可指定版本，如 ./build.sh check 0.17.4）
./build.sh check

# 2. 归档旧 LPK、更新 package.yml 与 lzc-manifest.yml、构建新 LPK
#    完成后建议先审阅 diff 并提交代码审计 / PR
./build.sh bump <新版本>

# 3. 切流前备份微服 PostgreSQL（自动执行 gzip -t 与解压非空校验）
./build.sh backup

# 4. 预拉取镜像并执行无竞态原地升级
./build.sh pull && ./build.sh install

# 5. 按 package.yml 锁步升级本地 CLI（SHA256 校验 + 任务安全热重载）
./build.sh upgrade-runtime

# 6. 端到端全检：容器版本/健康、/readyz 迁移状态、HTTPS 入口、daemon 心跳
./build.sh verify
```

---

## 架构与关键机制说明

### 1. 服务端架构（懒猫微服 LPK）

- **包名**：`ink.akawa.ety001.multica`
- **容器**：`inkakawaety001multica-{postgres,backend,web,app}-1`
- **镜像策略**：**直引 `ghcr.io` 官方固定版本 tag，不做懒猫 registry 中转**（因许可证条款不上架应用商店）。
  - `backend`：`ghcr.io/multica-ai/multica-backend:vX.Y.Z`
  - `web`：`ghcr.io/multica-ai/multica-web:vX.Y.Z`
  - `postgres`：`pgvector/pgvector:pg17`
  - `build.sh` 已封禁历史遗留的 `sync` / `copy` 子命令，防止误改写 `lzc-manifest.yml`。
- **数据卷**（卸载重装不丢数据，改动 manifest 时禁止移除 `binds`）：
  - `postgres` → `/lzcapp/var/pgdata`
  - `backend` uploads → `/lzcapp/var/uploads`
- **双栈反向代理与限流授信**：
  微服内 `app` 反向代理容器为 IPv4/IPv6 双栈（`172.16.0.0/12` + `fc00::/7`）。
  上游在未配置 `REDIS_URL` 时默认启用内存级 Auth 按 IP 限流器，因此 `lzc-manifest.yml` 中 `backend` 必须同时配置：
  ```yaml
  - MULTICA_TRUSTED_PROXIES=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7
  - RATE_LIMIT_TRUSTED_PROXIES=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7
  ```
  否则经网关转发的登录/验证码请求会共享网关 IP 限流桶并触发 `429`。
- **部署参数保护**：`./build.sh params` 默认在微服端 `deploy_params_value.json` 已存在且非空时跳过写入，避免覆盖已配置的 SMTP / Resend 参数；仅在首次缺失或显式传 `--force` 时写入默认值。

### 2. 版本锁步与本地 Runtime 热重载

- **双端锁步原则**：服务端与本地 CLI/daemon 始终保持同一版本升级。`./build.sh upgrade-runtime` 默认读取 `package.yml` 中的 `version`，避免盲目追新造成协议不兼容。
- **托管方式**：本地 daemon 通过 `multica daemon autostart` 托管在用户级 systemd 单元 `multica-daemon.service` 下：
  - `ExecStart=/usr/local/bin/multica daemon start --foreground`
  - `RestartForceExitStatus=42`（用于无损热重载）
- **安全替换与双模重启**：
  `./build.sh upgrade-runtime` 会下载对应 GitHub Release 的 `multica-cli-<ver>-linux-<arch>.tar.gz` 与 `checksums.txt`，执行 `sha256sum -c` 校验后原子替换 `/usr/local/bin/multica`，并按当前运行状态自动分支：
  - **人工终端且 `active_task_count == 0`**：立即执行 `multica daemon restart` 并复核 `cli_version`。
  - **存在活跃任务（`active_task_count > 0`）或处于 Agent 任务上下文内**：**绝不调用 `daemon restart`、也不强杀 daemon**。daemon 会在任务排空后由内置 `auto-reload` 以退出码 `42` 触发 `multica-daemon.service` 自动热重载。
- **多 provider 活跃任务判据**：统一以 `multica daemon status --output json` 中的 `active_task_count` 为准，不再依赖单个代理进程名。

### 3. 子命令速查表

| 子命令 | 作用 |
|---|---|
| `./build.sh check [vX.Y.Z]` | 查最新稳定版（或指定版本），通过 OCI HEAD 校验 `ghcr.io` 双镜像及 GitHub Release CLI 资产与 `checksums.txt` |
| `./build.sh bump <版本>` | 执行 `check` 后归档旧 LPK、更新 `package.yml` 与 `lzc-manifest.yml`、构建新 LPK |
| `./build.sh lpk` | 将顶层旧 `*.lpk` 归档至 `rollback/` 后执行 `lzc-cli project build` |
| `./build.sh backup` | 在远端开启 `pipefail` 执行 `pg_dump \| gzip`，校验 `gzip -t` 与解压非空 |
| `./build.sh pull` | 在微服预拉取 `lzc-manifest.yml` 中指定的 `backend`、`web` 镜像，缩短停机窗口 |
| `./build.sh params [--force]` | 检查远端 `deploy_params_value.json`；默认保留现有非空配置 |
| `./build.sh install` | 校验顶层最新 LPK 版本与 `package.yml` 一致后上传并执行 `lpk-manager install`，轮询等待容器切换及 `backend` 达到 `healthy`（仅在未启动时补执行一次 `lpk-manager start`），就绪后再清理远端临时包 |
| `./build.sh upgrade-runtime [版本]` | 下载指定版本 CLI、校验 SHA256、原子替换二进制并按任务安全规则决定是否重启 daemon |
| `./build.sh verify` | 校验容器版本与健康检查、`/readyz`（`db` + `migrations`）、HTTPS 入口（Web `200` / API `404`）、CLI/daemon 版本与 `WS recently acked` 心跳 |
| `./build.sh rollback <版本\|lpk路径> [--with-runtime] [--yes]` | 回滚服务端至指定旧 LPK，可选联动回退本地 CLI |

---

## 数据库备份与回滚

### 1. 仅应用层回滚（无破坏性迁移时）

```bash
# 仅回滚服务端
./build.sh rollback <旧版本>

# 同时回退本地 CLI
./build.sh rollback <旧版本> --with-runtime
```

### 2. 含数据库层回滚（跨版本存在单向迁移时）

> 注意：`./build.sh backup` 生成的是普通 `pg_dump`（不含 `--clean --if-exists`），恢复前**必须清空重建目标库**，否则直接导入非空库会触发 `already exists` 并残留新版迁移对象。同时**只停止 `backend` 与 `web` 容器**，切勿执行 `lpk-manager stop`（会连带停止 `postgres` 容器）。

1. 先确认目标备份文件位于微服 `$LZC_BACKUP_DIR/`（如 `/lzcsys/data/multica-pg-backup/multica-v<旧版本>-<时间戳>.sql.gz`）并通过 `gzip -t` 校验；**操作前建议再执行一次 `./build.sh backup` 备份当前状态**。
2. 仅停止 `backend` 与 `web`（保持 `postgres` 运行），终止目标库残留连接后重建空库并导入备份：
   ```bash
   # 先加载或设置 LZC_SSH（例如 source .env.local）
   BACKUP_FILE="/lzcsys/data/multica-pg-backup/<备份文件>.sql.gz"

   ssh "$LZC_SSH" "BACKUP_FILE='$BACKUP_FILE' bash -euo pipefail" <<'EOF'
   test -s "$BACKUP_FILE"
   gzip -t "$BACKUP_FILE"

   # 仅停应用容器，保持 postgres 容器运行
   lzc-docker stop inkakawaety001multica-backend-1 inkakawaety001multica-web-1

   # 经 postgres 维护库终止残留连接并重建空库
   lzc-docker exec -i inkakawaety001multica-postgres-1 sh -c '
     set -eu
     db="${POSTGRES_DB:-multica}"
     user="${POSTGRES_USER:-multica}"
     psql -v ON_ERROR_STOP=1 -U "$user" -d postgres -v db="$db" -v owner="$user" <<SQL
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = :'\''db'\'' AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS :"db";
CREATE DATABASE :"db" OWNER :"owner";
SQL
   '

   # 导入备份
   gzip -dc "$BACKUP_FILE" | lzc-docker exec -i inkakawaety001multica-postgres-1 sh -c '
     psql -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-multica}" -d "${POSTGRES_DB:-multica}"
   '
   EOF
   ```
3. 执行 `./build.sh rollback <旧版本> --with-runtime` 拉起旧版服务端并可选回退本地 CLI，最后用 `./build.sh verify` 复核。

---

## 常见问题与注意事项

1. **`lpk-manager install` / `start` 报 `Request timed out.`**：客户端 HTTP 超时属已知现象，后台通常仍在继续拉起容器。`./build.sh install` 会持续轮询容器状态最多 180 秒，必要时才补执行一次 `lpk-manager start`，切勿盲目重复卸载重装。
2. **不要使用 `lzc-cli app install/uninstall`**：本机 `lzc-cli` 远端模式不可用，升级与安装统一走 `./build.sh install`（基于 `lpk-manager`）。
3. **`lzc-cli project lint` 提示非 `registry.lazycat.cloud` 镜像**：自用版本直引 `ghcr.io` 官方镜像，该商店规范提示属预期噪音，忽略即可。
4. **`daemon.log` 检索必须加 `grep -a`**：日志中可能混有二进制字节，不加 `-a` 会误判无匹配；升级重启窗口内出现少量 `heartbeat failed ... error=EOF` 属正常断连，恢复后持续出现 `WS recently acked` 即健康。
5. **微服操作禁忌**：禁止从 `/`、`/data`、`/lzcsys/data` 做全盘递归搜索；若未配置 SMTP/Resend，登录验证码会打印在 `backend` 容器日志中（查找 `[DEV] Verification code`）。
6. **若 `ghcr.io` 拉取波动或超时**：镜像拉取依赖微服直连公网，耗时可能在 2～10+ 分钟间波动；异常时先在微服手动 `lzc-docker pull` 复现定位。
