# MintMusic v2 插件系统移植说明

本目录记录把 MintMusic 从「内置音源 + v1 JS 插件」迁移到 CeruMusic v2 插件体系的实现。
目标制品：`洛雪兼容环境1.2.3 (1).js`（manifest id `ceru.lx-environment`，v2 单文件制品）。

## 已实现的分层

```
lib/features/plugin/
├── domain/v2/v2_models.dart              # manifest / provider / guest / TrackRef / 权限模型
├── data/v2/
│   ├── js_literal_parser.dart            # 静态解析 JS 对象字面量（不执行代码）
│   ├── plugin_artifact_reader.dart       # 读取 exports.manifest，校验 manifestVersion==2
│   ├── v2_plugin_host.dart               # activate(ctx) + Provider 注册 + invokeProvider
│   └── guest_store.dart                  # LX 音源作为 Guest 在独立 runtime 运行
├── platform/
│   ├── v2_prelude.dart                   # __ceruRequire + ctx + 宿主能力桥（沙箱边界）
│   └── js_engine_service.dart            # v2HostCall / v2Register 消息处理
├── application/v2/
│   ├── v2_plugin_service.dart            # 安装/激活/路由/权限/Guest 生命周期
│   └── v2_song_adapter.dart              # v2 标准数据 ↔ Song / LyricResult
└── application/music_source_manager.dart # 搜索/播放地址/歌词优先走 v2 Provider
```

## 调用链

### 安装
`插件管理页 +` → `PluginService.selectAndAddPlugin`
→ `PluginArtifactReader.tryRead()`（静态读 manifest）
→ v2 则 `V2PluginService.install()`（sha256 文件名、权限声明持久化、导出 bootstrap）
→ `V2PluginHost.load()`（JS 引擎 + v2 前导 + `exports.activate(ctx)` + Provider 注册回填）。

裸 LX 脚本直接安装现在会明确报错，并引导用户先安装「洛雪兼容环境」v2 插件。

### 搜索
`MusicSourceManager.search()` → `V2PluginHost.invokeProvider('tracks.search')`
→ 兼容环境自身实现的搜索（不依赖 LX 子插件）→ `V2SongAdapter.parseSearchPage()` → `Song`。

### 播放地址
`MusicSourceManager.getMusicUrlResultCandidates()`
→ `tracks.resolve(ref, quality)` → 兼容环境 `ctx.guests.invoke(guestId,'musicUrl',...)`
→ Guest runtime 中 bootstrap 合成的 `lx` 事件回调 → LX 脚本返回 URL
→ `V2SongAdapter.toMusicUrlResult()`。

### 歌词
`getLyricResult()` → `tracks.lyrics(ref)` → 兼容环境的 CrLyric 文档 → `V2SongAdapter.parseLyrics()`。

## 安全边界（对应 CeruMusic v2）

- 插件只拿 `ctx`，拿不到 Node/Electron/Dart 原生对象；
- 所有宿主能力经 `v2HostCall` 白名单，默认拒绝（未知 method 直接返回错误）；
- `__ceruRequire()` 只暴露受控模块白名单（`@ceru/crypto`、`@ceru/legacy-http` 等）；
- Guest 与父插件使用**两个独立 JS 引擎**，Guest 只能响应 `musicUrl`；
- Guest 网络请求独立授权，宿主对私网地址要求 `network.private`；
- manifest 必须在安装阶段静态可解析（`manifestVersion === 2`）。

## UI 变化（已全面复刻 CeruMusic v2 插件管理界面）

`settings/presentation/plugin_management_page.dart` 已整体重写，对齐桌面端
`src/renderer/src/components/Settings/plugins.vue` + `PluginRoutingPanel.vue`：

- 顶部双标签：**插件管理 / 能力分配**；
- 插件管理页：标题+副标题（已安装 N 个插件 · M 个运行中）、添加按钮、搜索框、
  全部/运行中/未使用 过滤器，卡片列表；
- 卡片采用 44px 图标块 + 信息列 + 操作区三栏布局（窄屏自动换行为上下布局，
  操作区用 `Wrap`，修复了之前按钮横向溢出 19px 的问题）：
  - 名称 + 格式徽标（原生「澜音」蓝 / 子插件使用 adapter 自定义颜色如 LX）+ 版本
  - 两行截断描述
  - 状态标签（运行中 / 未使用 / 加载异常）、作者、来源标签、依赖父插件、加载错误块
  - 操作：`使用/关闭`、`权限`、`配置`（v2 插件）、`⋯` 菜单（查看日志 / 卸载插件）
- **卸载功能**：v2 插件与 LX 子插件均可通过 ⋯ 菜单卸载，带桌面端同款确认弹窗；
- 洛雪子插件与父插件**平铺在同一列表**（与桌面端 `listedPlugins.flatMap` 一致），
  显示 `依赖 洛雪兼容环境` 与固定描述；
- 添加插件对话框：格式下拉（澜音插件 v2 + 各兼容环境的 LX 格式）、本地/在线导入、
  URL 输入；本地导入只打开一次文件选择器；
- 权限对话框与配置对话框沿用桌面端的卡片式布局与字段编辑体验；
- 能力分配页按来源（wy/tx/kg…）列出已注册能力与方法，显示提供插件名。

## 已修复：BigInt 语法不兼容

真机导入报 `v2 插件代码执行失败: SyntaxError: invalid number literal at <eval>:17714`。
根因：v2 制品的咪咕 MRC 歌词解密与 buffer polyfill 使用了 BigInt 字面量
（如 `var DELTA = 2654435769n`），而 flutter_js 0.8.7 的 QuickJS 未启用 BigInt。

修复：`lib/features/plugin/data/v2/v2_source_patcher.dart` 在**执行前**对源码做两步补丁：
1. 去掉所有 `123n` 的 `n` 后缀、`BigInt(...)` → `Number(...)`，使 QuickJS 能解析；
2. 把真正依赖 BigInt 的 MRC TEA 解密整段替换为「两个 32 位字」实现的等价算法。

已用 `node --check` 验证补丁后的 1.2.3 制品语法正确，且 `test/v2_source_patcher_test.dart`
覆盖真实制品。该补丁同时作用于 LX Guest 脚本。

**安装成功但列表不显示**：v2 插件存放在独立的 `installed_v2_plugins` key，
而插件管理页原本只读 `PluginRepository` 的 `installed_plugins`。已改为
`PluginsNotifier.build()` 合并两份列表，并把 v2 插件单独渲染在页面顶部的「v2 插件」区。

**需要配置的插件安装失败**（如 `cr2-music-source-paid`，报「音源 API 地址无效」）：
v2 插件在 `activate(ctx)` 里读取 config，未配置时必然抛错。已改为安装阶段只做静态校验，
激活失败时保留安装并记录错误；新增 `V2PluginService.setConfig()` 与 UI「配置」按钮，
保存后自动重新激活。卡片上会显示激活失败原因。

后续真机又暴露 QuickJS 缺少 Web 标准库：`'TextEncoder' is not defined`。
已在 `v2_prelude.dart` 补齐 `TextEncoder` / `TextDecoder` / `URL` / `URLSearchParams` /
`btoa` / `atob`，以及 `Promise.prototype.catch/finally`、`Object.fromEntries/hasOwn`、
`Array.prototype.at`、`String.prototype.replaceAll` 等 ES2019+ API。

**「使用」洛雪子插件无效果 / 发现页无数据（已修复）**：
- `V2PluginService.initialize()` 原先被多处重复调用（日志中可见 4 次），每次都重建
  `GuestStore`，导致刚选中的 LX 音源被重置。现已加 `_initialized` 幂等保护，
  并把选中的 Guest 持久化到 `v2_selected_guests`，启动时恢复；重新启用插件时也会重新激活。
- 发现页的歌单/排行榜此前仍走内置 Dart 源（直连失败）。现已把
  `playlist.tags` / `playlist.list` / `playlist.detail` / `rank.boards` / `rank.list` /
  `playlist.search` / `search.hot` / `search.tips` 这些 v2 action 接入
  `MusicSourceManager` 的对应方法；`getDiscoverSupportedSources()` 也纳入 v2 音源。
- 权限方面：`http.request` 对 manifest 中声明的必选权限（如 network.request）自动授予，
  可选权限（network.private）由 UI 授权；现在数据请求真实走通后会触发该逻辑。

**LX 音源搜索正常但播放失败「所有音源均不可用」（已修复）**：
根因是 v2 协议返回值形状不匹配：`ctx.guests.list()` 按协议必须返回
`Promise<GuestInfo[]>`（裸数组），宿主却返回了 `{'guests': [...]}`。
兼容环境内部执行 `guests.find(guest => guest.selected)` 时对对象调用 `.find`
抛 TypeError，被 `resolve` 捕获后一律返回 NETWORK_ERROR。现已改为返回裸数组，
并补了回归测试 `test/v2_guest_protocol_test.dart`。

同时修复：
- `GuestStore` 加载 LX 脚本后没有泵 flutter_js 的 Promise 队列，导致 LX 音源
  异步 `lx.send('inited')` 永远不触发、`ctx.ready({providers})` 不执行，
  Guest 的 providers 为空。现会在加载后持续 `executePendingJob()` 直到 ready。
- `V2SourcePatcher` 放宽兼容环境的 `tracks.resolve` 能力校验：Guest 尚未上报
  providers 时仍按请求音质尝试解析，由 Guest 自身决定是否支持。
- Guest 的 `lx.request` 平铺 HTTP 参数此前被误读为 GET，现已兼容平铺/嵌套两种形状。

**播放全部失败 `cannot read property 'id' of undefined`（已修复）**：
用 Node + vm 复现确认：兼容环境 `tracks.resolve` 内部会执行
`ctx.log.info(`[request:${operation.id}] …`)`。v2 协议要求宿主把 `OperationContext`
作为**最后一个参数**传入，而我们的 `V2PluginHost.invokeProvider` 之前传的是
`'null'`，导致 `operation === undefined`，在到达 LX Guest 之前就抛错，
表现为「播放失败，正在尝试自动换源 / 所有音源均不可用」。
现已由宿主始终构造 `{id, deadlineAt, signal:{aborted:false}}` 并传入。

同时修复：
- `@ceru/crypto` 的 `createCipheriv` 之前直接抛错，导致兼容环境自带的
  search / playlist.list / playlist.tags（网易云 weapi/eapi）全部失败。
  现实现 Node 风格 Cipher（update 缓冲 + final 调 Dart AES 桥）。
- HTTP 桥对 `form` 对象按 application/x-www-form-urlencoded 编码，
  缓解部分平台 API 的 "try max num"。

**URL 返回但播放失败 `No host specified in URI None`（已修复）**：
直接请求日志里的地址发现：`http://mcp.../tx.php?id=tx_0027oMO61wWi55...` 返回
302 `Location: None`；把 id 换成裸值 `0027oMO61wWi55` 后返回真实音频 CDN 地址。
根因是内置 Dart 源生成的 `Song.id` 带来源前缀（`tx_xxx` / `kg_<hash>`）且不写 `lx`，
`V2SongAdapter.buildTrackRef` 把它原样当 songmid 传给 LX 音源。
现已在 `buildTrackRef` 统一去前缀，并对酷狗使用 hash 作为标识（网易/QQ/酷我/咪咕用 songmid）。
补充测试：`test/v2_track_ref_test.dart`。

**关于内置源**：已移除。平台搜索、歌单、榜单、歌词、封面和播放地址全部由插件提供；
无插件或插件失败时如实显示空结果，不再回退到内置 Dart 平台实现。

**付费/需配置插件报「音源 API 地址无效」（已实现配置链路）**：
研究 CeruMusic 源码确认该字符串不在宿主代码里，是插件自己抛的。CeruMusic 的
`ctx.config.get()` 来自三层合并：manifest 默认配置 → 签名个性化配置 →
桌面保存的用户配置（浅合并、用户覆盖），且宿主不会延迟激活。
MintMusic 现已：
- `V2Manifest` 解析 `config` / `contributes.settingsPages` / `contributes.commands`；
- `V2PluginHost.load()` 把 manifest.config 与用户配置合并后注入 ctx.config.get()；
- 配置对话框用 manifest.config 的键预填（用户能看到需要填写的键名）；
- 支持 v2 schema drawer：`getConfigSchema()` 读取 `exports.resources.<view>` 的
  `schemaVersion:'1.0'` 表单，渲染 text-input/password/text 字段，提交时调用
  插件声明的 `submitAction`（带 `source:'settings-form'`），再写宿主配置并重新激活；
- 激活失败时也能从制品静态提取 schema/manifest，避免"配置按钮点不开"。

**关闭按钮无效（已修复）**：`PluginService.togglePlugin/uninstallPlugin` 只查 v1 的
`installed_plugins`，而 v2 插件存在 `installed_v2_plugins`，导致 `index==-1` 直接返回。
现先查 v2 存储再回退 v1。

**互斥切换（已实现）**：
- 启用「澜音 v2 音源」→ 自动关闭洛雪兼容环境 + 取消所有洛雪音源选中；
- 启用「洛雪音源」→ 自动关闭澜音 v2 音源 + 自动启用洛雪兼容环境；
- 启用「洛雪兼容环境」→ 自动关闭独立 v2 音源。

**澜音 v2 插件 resolve 返回 NETWORK_ERROR（已修复）**：v2 HTTP 协议有三种不同的
响应形状，我们之前把 `ctx.http.request()` 的返回拆成了裸 body，而插件
（SDK 的 createHttpClient）期望 `{status, headers, body}`，导致 `result.status` 为
undefined、`data` 为 undefined，插件判定"聆澜服务暂时不可用"。
现严格对齐 CeruMusic：
- `ctx.http.request()` → `{status, headers, body}`（body 由宿主 JSON 解析）
- `ctx.http.create().request()` → `{status, headers, data}`，`.get()/.post()` → 直接 data
- 支持 `json`/`form`/`query`/`baseURL`/默认 headers 与 Content-Type 自动设置
- 非 2xx 抛 HttpError；legacy-http bridge 同步改为读取 `data`
- Dart 宿主 `_executeHttp` 对 JSON 响应自动 jsonDecode

**澜音 v2 resolve 报 `cannot read property 'query' of undefined`（已修复）**：
拿到真实付费制品 `cr2-music-source-paid-1795320154852.js`（`local.linglan-source`
9.0.1）后确认：报错行（补丁后 eval 26275，源码 26239）是
`await ctx.permissions.query({ key: "fallback.hold" })` —— 我们的 v2 `ctx` 根本
没有 `permissions` 字段，`ctx.permissions` 为 undefined，于是读 `.query` 抛异常。
该分支在进入冷却（429/401/403 后 `pausedUntil` 被置位）时必走，所以每次播放都失败。

修复（对齐 CeruMusic 核心默认行为，**绝不返回 granted**）：
- `v2_prelude.dart` 补齐 `ctx.permissions`（`query`/`request`/`getGranted`/
  `requestGroup`）和 `ctx.ui.toast` / `ui.dialogs` / `ui.playlistImport.open` /
  `ui.pluginUpdate.request`（插件的限流分支会无条件调用 `ctx.ui.toast`，缺了会二次崩溃）；
- `v2_plugin_service.dart` 的 `handleHostCall` 增加 `permissions.*` 与
  `ui.playlistImport.open` 宿主分支，未实现权限一律返回 `{status:'denied'}`。

用 Node + 真实插件制品完整复现验证：修复前在「收到播放解析请求」后立即抛
`.query` 异常；修复后日志走到「播放地址解析成功」，`tracks.resolve` 返回
`{"ok":true,"url":"..."}`。

（顺带保留：`V2SongAdapter.buildTrackRef` 的 `query`/`request.query`/`data.query`
兼容字段与 `__mintV2InvokeProvider` 的 `[V2Diag]` 异常诊断。）

**后续：插件进入 60s 冷却，全部返回 RATE_LIMITED（排查中）**：
真机日志显示 `.query` 崩溃已消失，但每次 resolve 都打印「音源仍在冷却，未发送解析请求」，
返回 `RATE_LIMITED`。冷却由插件在收到 401/403/429 时置位 `pausedUntil`（60s）。
验证结果：
- 用真实制品 + 我们的 bridge 直连 `https://source.shiqianjiang.cn/api/music/url`
  （manifest 默认 key `CERU_KEY-...`）→ **HTTP 200 + 有效 url**，resolve 成功；
- 用错误/空 key → **HTTP 401**（未授权）→ 触发插件冷却。

因此真机上的 401 极可能是**配置抽屉里保存的空/错误 apiKey 覆盖了 manifest 默认值**。
已做的加固：
- `V2PluginHost.load` 的 config 合并忽略空值（空 apiKey/apiUrl 不再覆盖 manifest 默认）；
- `v2_prelude` 的 `httpRequest` 增加 `[V2Http]` 诊断：非 2xx 或业务码非 0/200
  时把真实 status/code/body 打到 logcat。

下次复现请抓 `[V2Http]` 行（会显示真实 status 和 code），并确认插件配置里
apiUrl/apiKey 的值。冷却是插件内存态，重装/停用再启用插件可立即清零。

**根因确定（已修复）：查询参数在 QuickJS 里丢失**：`[V2Http]` 诊断显示
请求 URL 是裸的 `.../api/music/url`（**没有任何查询参数**），服务因收不到
`source/songId/quality` 返回 `403 当前卡密不支持该平台或音质` → 插件进入冷却。
原因是 v2 prelude 的 `http.create().request()` 用
`new URL(url).searchParams.append(...); url = parsed.href` 拼查询参数，
而 QuickJS 的 URL polyfill 里 `href` 是构造时写死的字符串、不是 live getter，
修改 `searchParams` 后 `href` 不变，参数被丢弃（Node 原生 URL 的 href 是 live
getter，所以之前的 Node 复现没暴露这个问题）。

修复：
- 新增 `appendQueryParams()` 直接手工拼 `?a=b&c=d`，完全不依赖 URL polyfill；
- URL polyfill 的 `href` 改为 `Object.defineProperty` live getter（防御性）。

验证：Node 测试**强制使用我们的 polyfill**（移除原生 URL/URLSearchParams）后，
请求 URL 正确带上 `?source=tx&songId=...&quality=320k`，`tracks.resolve` 返回
真实播放地址。新增 `v2_prelude_http_test.dart` 回归测试防止该写法回归。

## 去除内置源，完全走插件（已实现）

对照 CeruMusic `src/main/services/musicSdk/service.ts` 与 `src/renderer/src/views/music/*`，
把发现页/搜索页/歌词/封面的数据获取全部改为标准 v2 Provider 方法，并移除内置 Dart 音源：

**MusicSourceManager 改动**
- 删除内置源字段/实例化/imports/dispose，`getBuiltInSource` 等一并移除；
- `getAvailableSources` / `getSearchSupportedSources` / `getDiscoverSupportedSources`
  不再回退 `SourceInfo.builtInSources`；
- 新增 `_invokeV2ProviderForSource` / `_invokeV2ProviderMap` 通用调用器；
- 各数据方法改用 CeruMusic 标准方法：
  - 推荐/分类歌单：`playlists.list`（ResourceRef kind=`playlist-category` + 页码游标）
  - 歌单标签：`playlists.categories`（含 `extensions.hot/group`）
  - 排行榜：`charts.list`、`charts.getTracks`
  - 歌单详情：`playlists.get`
  - 歌单搜索：`playlists.search`
  - 歌曲搜索：`tracks.search`（原有）
  - 歌词：`tracks.lyrics`（`getLyric` 也补了 v2 路径）
  - 封面：`artwork.get` action + `tracks.artworkHires` provider（此前完全没有 v2 路径）
  - 搜索建议：`search.tips` action，入参修正为 `{'query': ...}`（之前误用 `keyword`，插件读 `input.query` 必失败）

**V2SongAdapter 新增解析**：`parseCategories` / `parseHotCategories` / `parseCharts` /
`parseArtwork` / `parseTrackItems`，并增强 `parseStringList` 处理 `search.tips` 的
`{order, songs:[{name,artist}]}` 分组结构。

**依赖清理**：`plugin_providers.dart` 删除内置源 providers；`tag_editor_page.dart`
歌词改走 `manager.getLyric(song)`；`search_providers.dart` 移除内置来源兜底。

用真实付费制品在 Node（强制 polyfill）验证：`playlists.categories`、`playlists.list`、
`charts.list`、`playlists.search`、`search.tips`（`query` 入参）均返回正确实体结构。

**注意**：tx/mg/wy 等平台的部分搜索/热搜失败，源于插件内嵌 LX 音源代码调用的平台 API
签名已过时（与 CeruMusic 桌面端一致，非宿主问题）；移除内置源后这些平台会如实显示空结果，
而不再被内置源数据掩盖。

## 平台识别 / 搜索失败修复（本轮）

**发现页识别不到插件平台**，两个根因：
1. `discoverSupportedSourcesProvider` 未 watch `pluginInitializedProvider` / `v2PluginInitializedProvider`，
   在 v2 插件异步激活完成前缓存了空列表。已补 watch（与搜索页 `allAvailableSourcesProvider` 对齐）。
2. 互斥启停下 `_v2.hosts` 只含一方插件；LX 兼容环境的音源还是运行时 `ctx.ready` 动态上报的
   （不在静态 manifest）。新增 `V2PluginService.allProviderDescriptors`：合并「激活宿主 manifest +
   已安装制品静态 manifest + LX Guest 动态上报 provider」，去重返回。`getPluginSupportedSources` /
   `getSearchSupportedSources` 改用它。两插件均声明 `tx/wy/kg/kw/mg/mix`（`music.search@1`），
   现全部可识别。图标补了 `qs/mix/all` 别名。

**`@ceru/crypto` createHash 一律返回 MD5（已修复）**：澜音 v2 的 QQ 音乐签名 `zzcSign` 用
`createHash('sha1')`，之前因 polyfill 忽略 algorithm 而用 MD5 算出错误签名 → QQ 搜索/热搜返回
`code=500001`。新增纯 JS `__mintSha1Hex`（已用 Node crypto 对拍验证 4 个向量全部一致），
`createHash` 按算法分发。注意：修复后签名正确（与参考实现逐字一致），但 QQ `musics.fcg`
仍返回 500001——这是插件内嵌 LX 音源代码调用的平台 API 已过时，CeruMusic 桌面端同样如此，
宿主无法修复。

**搜索不到歌曲 / 热搜为空（已修复，根因两个，均为宿主侧）**：
1. `@ceru/crypto` 的 `createHash` 忽略 algorithm 一律返回 MD5；澜音 v2 的 QQ 签名
   `zzcSign` 用 `createHash('sha1')` → 签名错误 → QQ 返回 `code=500001`。新增纯 JS SHA1
   （已与 Node crypto 对拍验证）。
2. `__mintCreateLegacyHttpBridge.httpFetch` 把对象 body 原样透传给 `ctx.http.create().request()`，
   Dart `_executeHttp` 见 `body is Map && method != GET` 就按**表单**编码；而插件签名是按
   `JSON.stringify(data)` 算的 → body 与签名不匹配 → 仍 `500001`。对齐 CeruMusic SDK
   `legacy-http.js`：对象 body `JSON.stringify` 并设 `Content-Type: application/json`，
   form 走 `application/x-www-form-urlencoded`，且复制 headers 时跳过继承键。

用真实付费制品在 Node 复现验证：修复前 QQ `code=500001`、搜索失败；修复后
`code=0` 且 `tracks.search` 返回 **20 条** 真实歌曲（含完整 ref/title/subtitle）。

**超时放宽**：v2 `invokeProvider` / `invokeAction` 的调用超时 30s → 60s（歌单/榜单内部串行
请求多平台 API 并重试，30s 在真机上频繁超时）。

## 平台数据缺失 / 时长 / 歌词（本轮修复）

**时长显示 4983:20（已修复）**：`parseSearchPage` 把 v2 的 `durationMs`（毫秒）直接
写进 `Song.duration`，而 `Song.duration` 约定为**秒**（`displayDuration` 做 `~/60`）。
299000ms 被当成 299000 秒 → 4983:20。改为 `durationMs ~/ 1000`。

**搜索歌曲播放无歌词（已修复）**：QQ 的 QRC 歌词是 3DES 解密后再 `unzipSync` 解压。
`@ceru/compression.unzipSync` 必须同步返回字节，旧桥 `cerumusic.utils.zlib.inflate`
是异步 Promise → 报 `unzipSync is not a function` / 解压失败。新增纯 JS 同步 inflate
（`__mintInflateSync`，已用 zlib.deflateSync 输出对拍验证），接入 `unzipSync`。
验证：真实插件 `tracks.lyrics` 返回 31KB 的有效 crlyric（含 plainText）。

**网易云等平台请求失败（根因：同步加密 API 全部走异步桥）**：插件的加密工具
`createCipheriv`(AES)、`publicEncrypt`(RSA)、`unzipSync` 都是同步语义，旧实现都返回
Promise，导致 `encSecKey` 为空、AES 结果为 Promise → 网易云返回空 body → 重试至超时。
修复：
- 纯 JS 同步 AES-128（ECB/CBC）`__aesEncryptSync`，`createCipheriv.final()` 改用它
  （已用 NIST AES-128 向量对拍：ECB/CBC 均匹配）；
- 新增 `syncCrypto` 同步桥（`sendMessage` 的 Dart 回调返回值直接同步回传 JS），
  `publicEncrypt` 改用它并返回真正的 Buffer（带 toString('hex')），encSecKey 现为正确 256 位 hex；
- 同步 inflate 接入 unzipSync。

**平台数据矩阵（Node + 真实插件验证）**：tx/kw/mg 的 playlists.list、charts.list、
search.hot、search.tips 均返回正确数据（tx 36/24、kw 36/32、mg 125/10）。wy/kg 的
失败在 Node 环境的空 body（无 Cookie / IP 限流），与内置源"回退代理"现象一致，属环境/插件
内嵌平台 API 时效问题；宿主加密链已对齐 CeruMusic。

**酷狗等平台 HTTP 0 / Connection reset（已修复）**：插件内嵌 LX 音源大量用
`http://` 明文 URL（如 `songsearch.kugou.com`），Android 9+(targetSdk 28+) 默认禁止明文
HTTP → Connection reset。CeruMusic 桌面端无此限制。在 `_executeHttp` 里对已知音乐 API
域名（kugou/kuwo/migu/163/qq/apple 等）把 `http://` 升级为 `https://`（这些域名均支持
HTTPS，实测 `https://songsearch.kugou.com` 返回真实数据）。

**回归测试**：`v2_sync_crypto_test.dart`、`v2_catalog_parsers_test.dart`（时长）、
`v2_legacy_http_test.dart`、`v2_sha1_test.dart`。

## 当前限制（待真机验证 / 后续迭代）

1. **`guest.lx` bootstrap 导出依赖运行时符号**：`GuestStore._readBootstrapModule()` 读取
   `V2PluginHost.extractBootstrapModule()` 取出的 `GuestLxModule.toString()`。不同打包器
   可能改变该顶层符号名；若导入 Guest 报「缺少 bootstrap 模块」，需在制品里按实际导出名调整。
2. **`@ceru/crypto` 只实现了 md5/aes/randomBytes/rsa 的常用入口**；`createCipheriv`
   等高级 API 未实现，遇到对应音源会明确报错。
3. **私网 IP 判断是字符串匹配**，不是严格的 IP 段解析；后续应换成 sockaddr 级别判断。
4. **内置 Dart 源仍保留作兜底**（迁移期安全网）。v2 插件存在时，音源列表与搜索/播放
   已优先使用 v2 Provider；确认稳定后可删除 `data/*_music_source.dart`。
5. **`flutter test` 无法验证 JS 激活链路**：QuickJS 原生库只在真实 App 环境可用。
   `test/v2_plugin_host_test.dart` 是默认跳过的真机冒烟测试。
6. **单插件启用策略未完全放开**：旧版 `_normalizeEnabledPlugins()` 仍限制 v1 插件只能
   启用一个；v2 插件由 `V2PluginService` 管理，可多插件并存路由。

## 验证清单

- [x] `flutter analyze` 无 error（仅既有 warning/info）
- [x] `flutter test` 全绿（含新增 artifact reader 测试，覆盖真实 1.2.3 制品）
- [ ] 真机安装 `洛雪兼容环境1.2.3 (1).js`，确认 Provider 注册与音源列表
- [ ] 真机导入一个 LX 音源，验证 `musicUrl` 解析与播放
- [ ] 验证歌词、封面、聚合搜索
- [ ] 低端 Android 上验证 1MB 制品的加载耗时与内存
