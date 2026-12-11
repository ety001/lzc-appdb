# Multica 升级文档

> 以后升级 multica 只看本文档。覆盖服务端（懒猫微服 LPK）与本地 runtime（CLI + daemon）。
> 最后执行并验证过的完整升级：2026-12-12，v0.14.1 → v0.15.0（服务端与 runtime 锁步）。
> 历史完整升级：2026-12-05，v0.8.0 → v0.14.1；2026-11-05，v0.6.1 → v0.8.0。
> 实测注记：① `build.sh install` 或 `lpk-manager start` 的 HTTP 请求会报 "[!] Request timed out."
> 但安装/启动实际在后台继续（容器停旧起新约 1-2 分钟），用 `lzc-docker ps` 核实即可，勿重装。
> 若遇 `install` 自动拉起与紧接着的 `lpk-manager start` 竞态导致 `backend`/`web` 未建起（`errmsg` 报
> `No such container`），等停止后单独再跑一次 `lpk-manager start ink.akawa.ety001.multica` 即可。
> ② ghcr web 镜像拉取耗时波动较大（2 分钟到 10+ 分钟不等），预拉这步要留足时间。

## 架构与版本锚点

- 服务端：LPK `ink.akawa.ety001.multica`，跑在懒猫微服 `root@192.168.199.52`（同网段直连，无跳板）。
  容器：`inkakawaety001multica-{backend,web,postgres,app}-1`。
- 镜像策略：**ghcr.io 官方源直引，不做懒猫 registry 中转**（因 license 无法上架商店，自用；
  `build.sh` 的 `sync`/`copy` 子命令是上架时代产物，**不要执行**，会覆盖镜像地址）。
- 数据卷：postgres → `/lzcapp/var/pgdata`，uploads → `/lzcapp/var/uploads`。
  卸载重装不丢数据（2026-10-13 与 2026-11-05 两次升级实测）。
- 本地 runtime：`/usr/local/bin/multica` + daemon（无 systemd 单元，PPID=1 detached）。
  `/usr/local/bin` 已 `setfacl u:ety001:rwx`（2026-11-05），面板升级按钮与 `multica update` 可用。
- **版本锁步原则**：服务端与 runtime 尽量同版本升级。官方 changelog 不写兼容性声明，
  不验证就跨大版本是赌博；锁步升级后两端均实测正常。

## 服务端升级步骤

1. **查最新版本与镜像存在性**：
   - Release：`https://api.github.com/repos/multica-ai/multica/releases?per_page=5`
   - ghcr tag：`https://ghcr.io/v2/multica-ai/multica-backend/tags/list?n=5000`（**必须带 n=5000**，
     默认分页只回最老的 tag，会误判新版本不存在）。web 仓库同理。带 anonymous token：
     先 GET `https://ghcr.io/token?scope=repository:multica-ai/<repo>:pull` 取 token。
2. **改版本号**：`lzc-manifest.yml` 里 backend/web 两处 image tag + `package.yml` 的 `version`。
3. **归档旧 LPK**：`mv *.lpk rollback/`（`build.sh lpk` 会 `rm -f ./*.lpk`）。
4. **构建**：`./build.sh lpk`。输出里的 appstore lint 警告（要求 registry.lazycat.cloud）是预期内
   噪音——自用不走商店，忽略。
5. **DB 备份**（升级前必做）：
   ```bash
   ssh root@192.168.199.52 "mkdir -p /lzcsys/data/multica-pg-backup && \
     lzc-docker exec inkakawaety001multica-postgres-1 sh -c 'pg_dump -U multica -d multica' | \
     gzip > /lzcsys/data/multica-pg-backup/multica-v<旧版本>-$(date +%Y%m%d-%H%M).sql.gz"
   ```
   备完 `gzip -t` 验完整性。
6. **预拉镜像**（缩短中断窗口）：
   `ssh root@192.168.199.52 "lzc-docker pull ghcr.io/multica-ai/multica-backend:v<新> && lzc-docker pull ghcr.io/multica-ai/multica-web:v<新>"`
7. **安装**：`./build.sh install`。
   实现是 scp LPK 到盒子 `/tmp` → `lpk-manager install`（原地升级，不卸载）→ `./build.sh params`
   兜底参数 → `lpk-manager start`。**不要用 `lzc-cli app install/uninstall`**：远端模式损坏
   （`Failed to check Lazycat Developer Tools in remote mode`，本机 `~/.lzc/` 为空无设备配置），
   且它失败时脚本里 `|| true` 会静默放行，看似跑完实则什么都没发生（2026-11-05 踩过）。
   只有路由/manifest 结构变更未生效时才需要卸载重装（`lpk-manager uninstall` + `install`，
   数据卷不丢，params 由 `./build.sh params` 重写）。
8. **验证**（全过才算完）：
   - `lzc-docker ps` ：backend/web 是新 tag、healthy（backend 健康检查含 `migrations ok`，
     顺带验证了旧库迁移）；
   - `lzc-docker exec inkakawaety001multica-backend-1 wget -q -O- http://localhost:8080/readyz`
     → `{"status":"ok","checks":{"db":"ok","migrations":"ok"}}`；
   - 入口（本机，裸 v6 绕 DNS）：先在盒上 `getent hosts multica.ecat.heiyu.space` 取 v6，然后
     `curl -sk --resolve multica.ecat.heiyu.space:443:[<v6>] -o /dev/null -w '%{http_code}' https://multica.ecat.heiyu.space/`
     → 200；api-multica 同法 → 404（Go 服务正常指纹）；
   - 本地 daemon.log 心跳 `WS recently acked` 连续，无新 `heartbeat failed`。
     **注意过滤旧告警要锚定行首时间**（`grep -E '^HH:'`），daemon.log 含二进制字节，
     **grep 必须加 `-a`**，否则可能整段误判无匹配（2026-11-05 实测返回假 0）。
9. **升本地 runtime**（见下节），两端一致后收尾。

## 本地 runtime 升级

- 常规：`multica update`（与面板升级按钮同一套逻辑，下载 latest 并原地替换二进制）
  → `multica daemon restart` → `multica daemon status` 确认 Version → daemon.log 心跳 acked。
- 手动装指定版本（update 只认 latest）：
  GitHub Releases 取 `multica-cli-<ver>-linux-amd64.tar.gz` →
  `install -m 755 <解包>/multica /usr/local/bin/multica`（目录可写，无需 sudo）→ restart。
- 重启窗口内无活跃 run 才动手：`pgrep -af 'venv/bin/hermes'` 不应出现带 `, acp` 的 multica 任务进程。

## 回滚

- 服务端：`rollback/` 里的旧 LPK → scp 到盒子 → `lpk-manager install`（同一路径，数据卷不动）。
- runtime：从 GitHub Releases 手动装旧版（见上节手动路径）。
- DB 层回滚：先恢复 `/lzcsys/data/multica-pg-backup/` 里最近一份 dump 再装旧 LPK
  （新版本 schema 迁移是单向的，跨大版本回滚大概率需要回库）。

## 坑与注意

- 部署参数当前状态：SMTP 全空，登录验证码打印在 backend 容器日志
  （`docker logs` 里找 `[DEV] Verification code`）。若以后配了 SMTP，
  `./build.sh params` 的兜底值要同步改，否则会把配置抹回空。
- 服务端升级窗口内 daemon WS 断连属预期，恢复后 daemon.log 会出少量 `heartbeat failed ... error=EOF`
  （集中在容器重启那一两分钟），之后 acked 连续即正常，不要当故障排查。
- ghcr 镜像拉取依赖盒子直连公网；某 tag 拉不动时先在盒上手动 `lzc-docker pull` 复现看报错。
- 盒子操作铁律：不从 `/`、`/data`、`/lzcsys/data` 递归搜索；multica postgres 卷必须有显式
  bind 挂载（manifest 已配，改动 manifest 时不要动 binds）。
