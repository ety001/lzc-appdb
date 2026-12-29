# wherdr (LazyCat MicroServer)

将 [`afloury/wherdr`](https://github.com/afloury/wherdr)（v3）打包为懒猫微服 LPK v2 应用。

## 版本信息

- **wherdr**：`3.2.5-dev`（`v3` 分支快照 `98d88e9343246846adbc2ab93ab398ad7e0ac560`，包版本 `3.2.5-dev.98d88e9`，MIT）
- **herdr-core (`hc`)**：`0.1.23`（Apache-2.0）
- **包名**：`ink.akawa.ety001.wherdr`

## 架构说明

容器内置一个轻量的本地 `herdr-core` 作为控制枢纽（Hub），`wherdr` 通过本地 Unix Socket（`HC_SOCKET=/tmp/herdr-runtime/herdr-core/default.sock`）与其通信；外部开发机通过 OpenSSH 执行 `hc connect` 接入。

选择该拓扑而非直接挂载/映射远端 `default.sock` 的原因：

1. 懒猫微服 `binds` 仅允许挂载 `/lzcapp/var`、`/lzcapp/cache` 等受控目录，无法直接挂载宿主机 Unix Socket。
2. `wherdr` v3 对 `HC_SOCKET` 直连的本机会话会直接读取本地 `~/.claude`、`~/.codex` 等 Transcript 文件；将远端开发机作为 **Core Machine** 通过 SSH 接入后，对话记录、文件浏览和配额统计都会通过 `machine.exec` 在远端正确读取。

### 关键配置说明

- **零补丁过网段校验**：配置 `HOST=0.0.0.0` 与显式私网 CIDR `WHERDR_TRUSTED_NETWORKS=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7`，既允许懒猫网关容器转发访问，又保持 `openNetwork: false`（不触发开放网络告警横幅）。
- **Host / Origin 同源透传**：`routes` 使用完整 `.lzcapp` 域名（`http://wherdr.ink.akawa.ety001.wherdr.lzcapp:8080`），保留浏览器原始 `Host` 头以通过 HTTP 写接口及 WebSocket（`/ws/events`、`/ws/term`）同源校验。
- **鉴权与 PWA**：`admin_only: true` 仅管理员可见；主站与 `/api/*`、`/ws/*` 均走懒猫 SSO 鉴权；`public_path` 仅放行 `/api/health`、`/manifest.webmanifest`、`/manifest-en.webmanifest`、`/icons` 与 `/favicon.ico`，以保证手机端无 Cookie 拉取 WebManifest。
- **权限降权与 SSH 初始化**：不使用 `run_as`（避免部分微服设备 idmapped 挂载触发 `EOVERFLOW`）。容器以 `root` 经 `tini` 启动 `entrypoint.sh`，修正挂载目录属主及 `.ssh` 权限、首次启动自动生成 `Ed25519` 密钥与 `StrictHostKeyChecking accept-new` 配置，随后使用 `setpriv` 降权到 UID/GID `1000`（`coder`）运行 `hc` 和 `wherdr`。

## 首次接入外部开发机

1. 在目标开发机安装并启动 `herdr-core`：
   ```sh
   curl -fsSL https://releases.herdr.dev/core/install.sh | sh && ~/.local/bin/hc server start
   ```
2. 打开 `wherdr` Web UI，在本地主机标签页点击 **New → Terminal**，读取容器自动生成的 SSH 公钥：
   ```sh
   cat ~/.ssh/id_ed25519.pub
   ```
   也可以在容器启动日志中查看首次生成的公钥。将公钥追加到目标开发机的 `~/.ssh/authorized_keys`。
3. 在 Web UI 打开 **Settings → Machines → Add machine**，填写 `user@<开发机IP或域名>`（可选 `:端口`），即可一次性通过首次 Host Key 信任并接入远端会话。

## 可选：开启 Passkey 应用锁

在懒猫 SSO 之外如需叠加应用级 WebAuthn Passkey 锁，可在 **Settings → Security** 开启，并在容器日志中查看 `First passkey: bootstrap token` 完成首个 Passkey 注册。

## 持久化目录

| 宿主机路径 | 容器路径 | 用途 |
| --- | --- | --- |
| `/lzcapp/var/wherdr` | `/var/lib/wherdr` | `wherdr` 状态数据、Web Push VAPID 密钥、订阅信息 |
| `/lzcapp/var/home` | `/home/coder` | SSH 密钥与 `known_hosts`、`herdr-core` 配置与状态 |

`XDG_RUNTIME_DIR` 指向非持久化的 `/tmp/herdr-runtime`，每次容器重启时重建，避免残留旧 Socket 影响启动。

## 构建、同步与升级

完整升级与自动化运维（含每日 03:00 cron 自动升级、微服部署、`nuc:~/tmp/` 传包、自动开 PR 与 Telegram 通知）见 [UPGRADE.md](UPGRADE.md)。

```sh
cd wherdr

# 检查 wherdr 与 herdr-core 最新版本
./build.sh check

# 手动构建三步曲（.lpk 已 gitignore，不提交到 Git）
./build.sh image   # 构建并推送镜像到 Docker Hub
./build.sh copy    # 同步到懒猫官方镜像源并自动回写 lzc-manifest.yml
./build.sh lpk     # 归档旧包并生成 .lpk

# 微服备份 / 安装 / 验收 / 传包到 nuc
./build.sh backup && ./build.sh install && ./build.sh verify && ./build.sh transfer
```
