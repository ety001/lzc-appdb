# Multica 维护记录

## 上架状态：无法上架

Multica 因协议问题无法上架懒猫应用商店（`package.yml` 中的 license 为
`"SEE LICENSE IN LICENSE"`，其许可证条款不允许通过应用商店分发）。
本目录下的 LPK 仅用于自用/本地部署。

## 镜像与版本策略

由于不再走应用商店上架流程，manifest 中的镜像直接引用官方固定版本 tag，
不再使用 `:latest`，也不再做 skopeo 中转或 `lzc-cli appstore copy-image`：

- `backend`: `ghcr.io/multica-ai/multica-backend:vX.Y.Z`（与 `package.yml` 锁步）
- `web`: `ghcr.io/multica-ai/multica-web:vX.Y.Z`（与 `package.yml` 锁步）
- `postgres`: `pgvector/pgvector:pg17`

`build.sh` 已封禁旧的 `sync` / `copy` 子命令以防止覆盖 `ghcr.io` 官方镜像地址。
同时 `lzc-manifest.yml` 中 `backend` 需保持双栈代理授信环境变量
`MULTICA_TRUSTED_PROXIES` 与 `RATE_LIMIT_TRUSTED_PROXIES`（含 `fc00::/7`）。

## 常用维护命令

常规升级完整流程以 [UPGRADE.md](UPGRADE.md) 为准，所有操作已收口至 `./build.sh`：

- `./build.sh check [vX.Y.Z]` — 预检最新版本、ghcr 双镜像与 CLI 发行资产
- `./build.sh bump <X.Y.Z>` — 预检、归档旧 LPK、改版本号并构建新 LPK
- `./build.sh backup` — 远端 PostgreSQL `pg_dump` 备份与完整性校验
- `./build.sh pull && ./build.sh install` — 预拉镜像并无竞态原地升级服务端
- `./build.sh upgrade-runtime [X.Y.Z]` — 锁步升级本地 CLI（SHA256 校验与任务安全热重载）
- `./build.sh verify` — 容器健康、`/readyz`、HTTPS 入口与 daemon 心跳验收
- `./build.sh rollback <版本|lpk路径> [--with-runtime]` — 应急回滚

## 私有配置与安全约束

- 本机微服 SSH 目标等私有信息统一放在 `multica/.env.local`（已加入 `multica/.gitignore`，参考 `.env.local.example`），禁止提交进仓库。
- `lzc-cli` 远端安装模式不可用，统一使用 `./build.sh install`（盒上 `lpk-manager install`）。
- 升级前必须先执行 `./build.sh backup`，改动 `lzc-manifest.yml` 时不要删除 `postgres`/`uploads` 的显式 `binds`。
