---
name: multitune
description: 多音盒为 AI 智能体提供多身份音乐播放器的 MCP 能力：管理身份（建档/改名/换头像）、管理歌单（建/改/删/排序）、管理曲目、查询播放状态、查看存储源与目录、创建扫描任务。智能体需要整理歌单、补录/移除曲目、查看播放状态、搜索音乐或管理车机播放器时使用。**当用户要求浏览/添加音乐目录、扫描音乐文件时，也必须使用本技能**。本技能通过 multitune MCP 服务调用本地播放器能力。
---

# MultiTune 多音盒

## 目标

当用户要求管理多身份歌单、查看播放状态、搜索音乐、管理存储目录或创建扫描任务时，主动使用 multitune MCP 服务完成，全程用中文反馈。不要等用户手动提醒"用多音盒"。

## 运行时说明

小龙猫的智能体运行时可能是 OpenClaw，也可能是 Hermes，两者的技能目录、工具命名前缀和 MCP 注册位置都不同。所以本技能不绑定任何单一运行时，判断标准只有一条：当前运行时是否已经把 multitune 注册成 MCP 服务。已注册就直接调用，不要再做地址发现。

工具名前缀由运行时生成，不是固定字符串。Hermes 下形如 mcp__hub__multitune_，例 mcp__hub__multitune_list_identities；OpenClaw 下前缀不同，通常形如 multitune_。以运行时实际列出的工具名为准，不要照抄本文档里的前缀。

参数以运行时真实 schema 为准。调用前先查 schema，Hermes 用 tool_describe，OpenClaw 读工具定义，不要凭文档猜参数。

MCP 注册位置不同。Hermes 在 ~/.hermes/config.yaml 的 mcp_servers，本机为 hub 指向 MCP Hub 地址；OpenClaw 在 openclaw.json 的 mcp_servers。想确认是否已注册，直接看对应文件。

只有「当前运行时未注册 multitune，且 /lzcapp/run/resources/mcp-providers/ 也不存在」时，才需要走下面的裸环境连接方式手工发现地址。Hermes 侧实测该目录不存在，那一节仅作原理参考，不要照做。

已知参数坑：搜索歌曲的参数是 q，不是 query，另有 limit / offset / source，source 取值 local 或 remote。

常见列表类调用建议显式传 identity_id，例如 list_playlists(identity_id=...) 和 get_playback_state(identity_id=...)。

## 身份注入

只要 MCP 是经微服的 MCP Hub 或网关注册进来的，Hub 会注入用户身份（X-HC-User-ID），list_storage_sources、list_directory、扫描任务这些文件系统类工具可直接使用。Hermes 实测 list_storage_sources 返回三个可用源（远程挂载、USB 挂载、我的文档），list_directory 可正常列出网盘根目录，不报「无法识别当前用户」。

只有直连应用外部域名且未登录时才会缺身份，此时报「无法识别当前用户，拒绝访问文件系统」，应改用内部入口或检查登录态。

传参路径一律使用工具返回的 path。同一份存储在不同运行时或容器里挂载点可能不同，例如 Hermes 容器内网盘挂在 懒猫网盘，而工具返回的是带用户段的 懒猫网盘/ety001，不要臆测路径。

## 裸环境连接方式（动态发现，不要猜测地址）

1. 若 /lzcapp/run/resources/mcp-providers/ 目录不存在，说明当前环境已由 MCP Hub 预注册，直接调用工具，不必继续。
2. 先读取系统内置的 `lazycat-local-resource` skill（`/lzcapp/run/resources/skills/system/lazycat-local-resource.skill/SKILL.md`），按它给出的规则发现当前微服可用的 MCP provider。
3. 在 `/lzcapp/run/resources/mcp-providers/` 下找到 `multitune` provider，读取其 `mcp.yml` 中的 `endpoint` 字段。
4. 按 `.lzcx` 应用间访问规则拼接完整地址：`http://app.ink.akawa.ety001.multitune.lzcx/mcp`。
5. 若当前环境无法解析 `.lzcx`：直接连接网关 IP，但请求的 `Host` 头必须保持为 `app.ink.akawa.ety001.multitune.lzcx`；也可以通过当前微服的外部域名访问（`https://multitune.ecat.heiyu.space/mcp`，但未登录请求不会注入用户身份，文件系统相关工具会返回「无法识别当前用户」）。
6. 连接后使用 `identity_*` / `playlist_*` / `song_*` / `playback_*` / `filesystem_*` / `scan_*` 系列工具。

## 工具速查

- 身份：`list_identities` / `get_identity` / `create_identity` / `update_identity` / `delete_identity` / `set_default_identity`
- 歌单：`list_playlists` / `get_playlist` / `create_playlist` / `update_playlist` / `delete_playlist` / `add_songs_to_playlist` / `remove_song_from_playlist` / `update_playlist_song_order` / `get_playlist_progress`
- 曲目：`search_songs` / `get_song`
- 播放：`get_playback_state` / `save_playback_state`
- 文件系统（调用前确认当前用户已登录/已注入身份）：`list_storage_sources` / `list_directory`
- 扫描：`create_scan_job` / `get_scan_job` / `list_scan_jobs`

## 工作流程

1. **整理歌单**：`list_playlists` 确认歌单 → `search_songs` 找曲目 → `add_songs_to_playlist` 补录 → `update_playlist_song_order` 重排。
2. **播放状态**：`get_playback_state` 查看身份的播放进度；`get_playlist_progress` 查看歌单级记忆（歌曲、进度、播放模式）。
3. **扫描**：`list_storage_sources` 找到数据源 → `list_directory` 浏览 → `create_scan_job` 创建扫描任务 → `get_scan_job` 轮询。

## 注意事项

- 文件系统工具与扫描任务工具依赖网关注入的用户身份（`X-HC-User-ID`）。通过 `.lzcx` 内部入口访问时网关会注入身份；通过外部域名直接访问且未登录时，这些工具会返回「无法识别当前用户，拒绝访问文件系统」，应改用内部入口或检查登录态。（本实例走 MCP Hub，身份由 Hub 注入，不存在这个问题。）
- 身份/歌单/曲目等维护类工具属于共享数据，公开访问时不受身份影响。
- 错误与状态信息均为中文；任何失败都用中文说明，并给出下一步建议。
- create_scan_job 是异步的，返回 task 后要轮询 get_scan_job；历史任务里出现过 status=error 的记录，遇到失败先看 message 字段。
- get_playlist 默认只返回部分曲目（song_ids 为全量、songs 为部分），需要明细时翻页。
