---
name: multitune
description: 多音盒为 AI 智能体提供多身份音乐播放器的 MCP 能力：管理身份（建档/改名/换头像）、管理歌单（建/改/删/排序）、管理曲目、查询播放状态、查看存储源与目录、创建扫描任务。智能体需要整理歌单、补录/移除曲目、查看播放状态、搜索音乐或管理车机播放器时使用。**当用户要求浏览/添加音乐目录、扫描音乐文件时，也必须使用本技能**。本技能通过 multitune MCP 服务调用本地播放器能力。
---

# MultiTune 多音盒

## 目标

当用户要求管理多身份歌单、查看播放状态、搜索音乐、管理存储目录或创建扫描任务时，主动使用 multitune MCP 服务完成，全程用中文反馈。不要等用户手动提醒"用多音盒"。

在 Hermes Agent（懒猫 Hermes 实例）中使用
本实例已把多音盒注册为 MCP 服务（hub），工具已经直接可用，不需要再做任何地址发现：工具名为 mcp__hub__multitune_<tool>（例：mcp__hub__multitune_list_identities）。

下文「连接方式」一节只适用于没有 MCP 预注册的裸环境；本实例里 /lzcapp/run/resources/ 不存在、config.yaml 里也没有 multitune 条目，按那节去读 mcp.yml 会找不到文件，不要去试。
实际调用参数以 tool_describe(name='mcp__hub__multitune_xxx') 返回的 schema 为准。
已知参数坑：搜索歌曲的参数是 q（不是 query），另有 limit / offset / source（local|remote）。
常见列表参数显式传 identity_id，例如 list_playlists(identity_id=...)、get_playback_state(identity_id=...)。
本实例的 MCP 走懒猫 MCP Hub（config.yaml 里 mcp_servers.hub → http://169.254.107.14:8080/mcphub/...），Hub 会注入用户身份，所以 list_storage_sources / list_directory / 扫描任务这些文件系统类工具在这里可直接用，实测返回 /lzcapp/media/RemoteFS/ety001、/lzcapp/media/media、懒猫网盘/ety001 三个源，不再出现「无法识别当前用户」。
存储源路径与 Hermes 容器内看到的路径不同（容器里网盘是 懒猫网盘），传参一律用工具返回的 path。
## 连接方式（仅裸环境需要：动态发现，不要猜测地址）

1. 先读取系统内置的 `lazycat-local-resource` skill（`/lzcapp/run/resources/skills/system/lazycat-local-resource.skill/SKILL.md`），按它给出的规则发现当前微服可用的 MCP provider。
2. 在 `/lzcapp/run/resources/mcp-providers/` 下找到 `multitune` provider，读取其 `mcp.yml` 中的 `endpoint` 字段。
3. 按 `.lzcx` 应用间访问规则拼接完整地址：`http://app.ink.akawa.ety001.multitune.lzcx/mcp`。
4. 若当前环境无法解析 `.lzcx`：直接连接网关 IP，但请求的 `Host` 头必须保持为 `app.ink.akawa.ety001.multitune.lzcx`；也可以通过当前微服的外部域名访问（`https://multitune.ecat.heiyu.space/mcp`，但未登录请求不会注入用户身份，文件系统相关工具会返回「无法识别当前用户」）。
5. 连接后使用 `identity_*` / `playlist_*` / `song_*` / `playback_*` / `filesystem_*` / `scan_*` 系列工具。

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
