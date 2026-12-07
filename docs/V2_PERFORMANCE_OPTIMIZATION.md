# MintMusic V2 性能深度优化方案（已落地 + 路线图）

> 基线分析对象：CeruMusic 桌面版、CeruMusic-Mobile、Mio-Music v0.2.8、MintMusic（本项目）。
> 硬约束：**AMLL WebView 逐字歌词默认开启，永不作为降级对象**。
> 目标：低 / 中 / 高端 Android 设备均保持流畅丝滑。

---

## 1. 为什么 Mio-Music 能「开着 AMLL 也流畅」

Mio-Music（Tauri 2 + Vue 3 + Rust）没有删掉 AMLL、Pixi、Three 或频谱，它做的是**把负载搬出 UI 线程 + 给视觉层设预算**：

| 机制 | Mio 证据 | 本项目 V1 状态 |
|---|---|---|
| 播放时钟在原生侧，只以 5Hz 推 `player:time` | `src-tauri/src/player/engine.rs:1312-1325`（33ms poll，6 tick 一次事件） | Dart 200ms 全状态广播 + WebView 20Hz `evaluateJavascript` |
| 解码 / EQ / FFT / 网络 / 加密 / DB 全在 Rust | `src-tauri/src/player/engine.rs:83-89`、`src/lib.rs:60-153`、`db/mod.rs:26-30` | QuickJS v1/v2 跑在 UI isolate，8ms 节拍泵；无 DB |
| AMLL 逐字全保留，只关最贵的歌词模糊 | `src/components/Play/FullPlay.vue:774-791`、`src/store/playSetting.ts:5,11` | `enableBlur` 默认 true，全屏 σ40 模糊 |
| 背景默认半分辨率 30fps，掉帧降到 0.3/15/static | `src/types/background.ts:67-76`、`src/utils/performanceMonitor.ts:122-129` | 无预算、无降级，16s 无限动画每帧重建整屏 |
| 全屏无多层 `backdrop-filter`；移动端面板 `backdrop-filter:none` | `FullPlay.vue:977-983,1788-1790` | 全屏 `Opacity(0.02)` saveLayer + 全屏渐变叠层 |
| 严格可见性门控、卸载清理 | `FullPlay.vue:282-284,319-349,428-446` | 歌词页与歌页两套引擎并存 |

**核心判断**：卡顿不是因为「AMLL 贵」，而是因为本项目同时跑了**两个歌词引擎、两个时钟、20Hz IPC**，并把桌面级视觉负载全放在 UI isolate。V2 的策略是「保留效果、重定预算」，不是「关掉功能」。

四项目对照详见本文第 6 节。

---

## 2. 已实施改动（V2 Phase A / B / C 首批）

### 2.1 AMLL 时钟重构（A1）

- `amll_bridge/src/entry.js`
  - 新增 `setAnchor(ms, isPlaying)`：锚点由外部低频注入，**逐字时间在 WebView 内用 rAF 以 60fps 插值**（`tick()` 中 `player.setCurrentTime(anchor + now - anchorTick)`）。
  - `setPlaying` 重新锚定，避免播放状态切换时时间跳变。
  - `visibilitychange` 时停 / 启 rAF，页面隐藏不再空转。
- `lib/features/player/presentation/widgets/amll_lyric_player.dart`
  - 注入一段**兼容 shim**：已 checked-in 的 `amll-bundle.js` 没有 `setAnchor`，shim 在原 bundle 之上实现同样的锚点时钟；**bundle 重新构建后 shim 自动失效**，不会双驱动。
  - `_onTick` 从每 3 帧（≈20Hz）`evaluateJavascript` 改为**最多 1Hz** 推送锚点；seek / 播放状态变化时立即强制推送。
  - `didUpdateWidget` 用 `identical(oldWidget.lines, widget.lines)` 短路，避免 200ms 心跳时反复对全部歌词行做哈希。
  - `enableBlur` 默认 `false`（对齐 Mio），但 `enableSpring / enableScale / wordFadeWidth=0.5` 与逐字渲染完全保留。

> 效果：跨 bridge 调用从约 20 次/秒降到 ≤1 次/秒，逐字高亮从 20fps 提升到 60fps。

### 2.2 单歌词引擎（A2）

- `lib/features/player/presentation/full_player_page.dart` / `lyric_page.dart`
  - AMLL 开启时**不再挂载** `LyricScrollView`（原来用 `Visibility(maintainState/mainAnimation/maintainSize: true)` 常驻，隐藏的列表仍按 1Hz 位置重建并参与布局，隐藏的 60fps Ticker/CustomPaint 也仍在跑）。
  - AMLL WebView 仍保持挂载，通过 `Offstage`/`TickerMode`/`freeze()` 冻结，避免路由转场时平台视图 detach 闪烁。

### 2.3 低频状态与音频广播（C）

- `lib/features/player/application/playback_controller.dart`
  - 新增 `playbackPositionProvider`（1Hz），供歌词/WebView 订阅；高频 position 仍留在主状态供进度条使用。
  - 4 处整 state watch 改为 `.select`：`currentSongIdentityProvider`、`playlist_detail_page`、`local_playlist_detail_page`、`play_queue_sheet`。
  - 队列落盘间隔 5s → **10s**（encode 已移入 isolate，10s 节拍开销可忽略；另在「开始播放 / 切歌 / seek / 退后台 / 退出」强制落盘）。
  - 恢复只还原队列与 UI（`state.position` 仍为 0），起播前任何落盘都**沿用存档进度**（`_restoredPendingSongId` / `_restoredPendingPosition`），否则「恢复后什么都不做直接清后台」会把 1:15 覆盖成 0:00；真正起播后（`_restoreAndPlay` 消费进度）才按实时位置落盘，与 CeruMusic 只在 `isPlay` 为真时写 `currentTime` 一致。
- `lib/features/player/platform/audio_handler.dart`
  - 删除无节流的 `playbackEventStream → _broadcastState()` 链路，改为 `playerStateStream` 只在 `playing/processingState` **签名变化**时广播。
  - MediaSession 进度广播间隔 200ms → **1s**（`audio_service` 推荐值）。
- `lib/features/player/presentation/lyric_page.dart`
  - AMLL 歌词消费者改订阅 1Hz `playbackPositionProvider` + 独立的 `isPlaying` select。

### 2.4 分级画质预算与自动降级（B）

新增 `lib/core/performance/quality_budget.dart`：

| 档位 | 背景动画 | 全屏模糊 σ | 歌词行模糊 | 频谱 |
|---|---|---|---|---|
| high（桌面/默认） | 开 | 12 | 开 | 80 柱 |
| medium（Android 默认） | 开 | 8 | 关 | 48 柱 |
| low（自动降级后） | 静态 | 0 | 关 | 关闭 |

- `FrameBudgetMonitor` 用 `SchedulerBinding.addTimingsCallback` 监测 UI/raster 帧耗时；连续约 300 帧超过 16.7ms 时一次性降到 low。
- **降级集合只包含背景 / 模糊 / 频谱；AMLL 逐字歌词与 `words` 数据永不参与降级。**
- `lib/main.dart`：启动后开启 monitor；取消冷启动双字体 base64 预热（字体改为首次打开歌词页时按需加载，压缩后注入量约 2.3MB，见 2.11）。

### 2.5 栅格减负

- `lyric_page.dart`：全屏 σ40 模糊改为按档位 σ≤12，并包 `RepaintBoundary`；`AnimatedBuilder` 改为 `child:` 缓存静态层，每帧只做 `Transform.scale`，模糊/渐变不再逐帧重栅格化。
- `full_player_page.dart`：同样对背景层做 `child:` 缓存；删除全屏 `Opacity(0.02)` 的 saveLayer，改为 `ColoredBox(0x05FFFFFF)`；频谱由 24 个 `AnimatedContainer` 改为普通 `Container`，柱数按档位；封面解码 1536² → 768² + `FilterQuality.medium`（解码内存降为 1/4）。
- `cover_color_extractor.dart`：取色前用 `ResizeImage(64×64)` 解码，避免每切歌把整张原图 rawRgba（可达数十 MB）拷进 isolate。

### 2.6 图片缓存分级与 LRU（P2）

- `QualitySettings` 新增三档图片预算：
  - decoded-image cache：48/24/12MB（120/80/40 张）
  - MediaStore 封面字节缓存：32/16/8MB（提取质量 90/75/60，尺寸 512/256/128）
  - 网络封面字节缓存：24/12/8MB（无法测量布局尺寸时才回落到默认解码边 256/128/96；正常情况下按「布局尺寸 × DPR」解码，受上限 1024/640/384 约束）
- `lib/main.dart` 不再固定写死 120/48MB；`lib/app/app.dart` 在首帧和画质降级时调用 `_applyImageBudgets()`，立刻裁剪超限缓存。
- `CoverCacheService.configureBudget()` / `MusicCoverImage.configureCacheBudget()` 会按当前档位重设预算并立即淘汰最旧条目。
- `local_providers.dart` 的封面预热只取 `coverPrefetchLimit`（200/80/30）首段，并发 10 → 4，避免冷启动把缓存灌满。
- `MusicSourceManager` 的 6 个 TTL Map 改为统一 LRU + 过期清理：
  - 热门歌单 24、歌单详情 120、搜索建议 120、搜索页 120、封面链接 300、聚合搜索 40。
  - `getPlaylistSongCount()` 的 in-flight Future 在完成时自清理，不再残留。
  - 榜单标题缓存同样限制为 64 条。

### 2.7 大 JSON / 解析移出 UI isolate 与请求取消（P2）

- `local_music_repository`、`playback_controller`、`plugin_repository`：旧整表 JSON 的 encode/decode 改走 `compute` + **顶层函数**（`Isolate.run` 会把闭包外层上下文一起序列化，捕获到 `MusicAudioHandler` 内的 `BehaviorSubject` 时直接抛 `Illegal argument in isolate message: object is unsendable`，表现为保存/恢复静默失败）；播放状态保存加序号，只有最后一次快照能落盘。
- `lyric_controller`：LRC/YRC/逐字解析与 TTML 解析改走 `Isolate.run`，切歌不再在 UI isolate 扫描全部时间标签。
- `MusicApiService.get/getPlainText/getBytes/post` 统一支持 `CancelToken`。
- TTML 多镜像错峰竞速：首选 CDN 立即请求，其余镜像每 220ms 依次补位；命中后 `cancelToken.cancel()` 停掉在途请求与未启动的定时器。常态从「每首歌固定 4 份并发」降到 1~2 份。
- `MusicCoverImage`：每个实例持有 `CancelToken`，URL 变化或 widget dispose 时取消旧请求，列表复用单元格不再被旧字节覆盖。

### 2.8 QuickJS 微任务泵按需化（P1，部分）

- `JsEngineService` 删除常驻 8ms `Timer.periodic`。现在只有 `callPluginMethod()` 存在 pending 结果时才启动一次性 8ms 泵；空闲引擎不注册任何 Timer。
- v3 的 WASM/持续解密插件此前已通过 `V3PluginIsolateClient` 跑在独立 isolate；本次未改动。
- **v1/v2 完整 isolate 化仍未完成**：插件依赖 `syncCrypto` / `syncWasm` / `v2HostCall` 等同步宿主桥，Dart 侧实现依赖主 isolate 状态，无法直接 SendPort 同步转发。该部分单独跟踪，不把 AMLL 歌词作为降级对象。

### 2.9 本地曲库 SQLite/WAL（P1）

- 新增 `lib/features/local/data/local_library_database.dart`，`sqflite` 提升为直接依赖。
- 表结构：`local_songs(id PRIMARY KEY, title_lc, artist_lc, album_lc, payload)`，三项小写列均建索引；启动时尽力 `PRAGMA journal_mode=WAL`。
- `replaceAll` / `upsertAll` / `deleteByIds` 均使用事务 + batch；payload 的 `jsonEncode/jsonDecode` 在 isolate 中完成。
- `LocalMusicRepository.init()` 改为一次性 Future，优先读 SQLite；若库为空则一次性迁移旧 `shared_preferences` JSON blob 并删除旧 key。
- 新增 `searchLocalAsync()`：SQLite `LIKE` 查询在后台完成；同步 `searchLocal()` 保留给旧调用方。

### 2.10 下一首 URL 预取与 release 构建（P2/P3）

- `PlaybackController` 新增有界 URL 预取：当前歌开始后预取后续 3 首远程歌曲的播放地址，缓存上限 6 条、TTL 45 秒；设队列或清空队列时整体失效。
- 预取是 best-effort：失败不阻塞正常播放；真正切歌时若命中缓存则直接复用候选 URL 与 headers。
- Release 构建命令固定带 `--split-per-abi --obfuscate --split-debug-info=build/symbols`；最新实测产出 arm64-v8a / armeabi-v7a / x86_64 三个包（44.9 / 36.6 / 48.0MB）。

### 2.11 歌词字体压缩与双轨格式（P1）

歌词字体原先只有一份 7.42MB 的**双轴可变字体** `lyricfont.ttf`（阿里妈妈方圆体 VF，7043 字形）：`gvar` 4.55MB + `glyf` 2.35MB，体积几乎全在可变轴上。两条轴为 `wght` 200~700（默认 700）与 `BEVL` 1~100（默认 100）。

处理方式：**固定 `BEVL` 轴、保留 `wght` 轴**，再按消费端拆成两种格式。

| 用途 | 资源 | 体积 | 说明 |
|---|---|---|---|
| Flutter（非 AMLL 备用渲染） | `assets/fonts/lyricfont.ttf` | 7.42MB → **4.32MB** | 只固定 `BEVL=100`，`wght` 200~700 完整保留。cmap 仍为 7017 项，无缺字。 |
| AMLL WebView | `assets/fonts/lyricfont.woff2` | **1.75MB** | 同一份实例化字体转 WOFF2，CSS 以 `weight:'100 900'` + `format("woff2")` 注册。注入的 base64 从 9.9MB 降到 2.3MB（−77%），平台通道拷贝与常驻堆同步下降。 |

- 原始资源 7.42MB → 6.07MB；APK 内实际只增加约 0.26MB（`lyricfont.woff2` 已自带 brotli，zip 无法再压缩，而 TTF 能压到 56%），换来 WebView 注入的 base64 从 9.9MB 降到 2.3MB。
- **为什么能固定 `BEVL`**：`BEVL` 是设计变体轴，CSS 的 `font-weight` 与 Flutter 的 `TextStyle.fontWeight` 都无法触达它，两个消费端都只会拿到默认值 100。
- **为什么不能整体压成静态字体**：实测探针（`ui.ParagraphBuilder` 光栅化比对）证明 Flutter **会**把 `fontWeight` 映射到 `wght` 轴——`wght=400` 与 `wght=700` 的位图不同；一旦实例化到单一字重，非 AMLL 备用渲染的字重滑杆就会失效。固定 `BEVL` 后重新比对，`wght=400/700` 与原始双轴字体逐像素一致。
- 生成脚本（一次性构建步骤，产物已入库）：

```bash
python -m pip install fonttools brotli
python - <<'PY'
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

SRC = 'tool/fonts/lyricfont-original-vf.woff2'  # 原始双轴字体（无损 WOFF2 备份，不入包）
base = TTFont(SRC, recalcBBoxes=False, recalcTimestamp=False)
instantiateVariableFont(base, {'BEVL': 100}, inplace=True, updateFontNames=False)

base.flavor = None
base.save('assets/fonts/lyricfont.ttf')

base.flavor = 'woff2'
base.save('assets/fonts/lyricfont.woff2')
PY
```

- 原始双轴字体以 WOFF2 形式保存在 `tool/fonts/`（不参与打包），可随时反解回 TTF 重新生成。
- 注意：必须从**原始双轴字体**出发重新实例化，不能拿已处理过的文件反复跑；`BEVL` 一旦被永久删除就无法还原。
- **不做 CJK 子集化**：歌词文字动态不可预知，按 unicode-range 拆包只会把「一次性 base64 注入」变成多次请求，收益为负。

---

## 3. 仍待实施（按收益排序）

本节只列尚未落地或受限的项；已完成的 LRU、图片分级、Isolate 化、SQLite、预取与构建配置见第 2 节。

| 优先级 | 项 | 参考 | 状态 / 说明 |
|---|---|---|---|
| P1 | v1/v2 QuickJS 完整 isolate 化 | Mio `PluginRunner.ts:26-28`；已有 `v3_plugin_isolate_client.dart:45` 可复用 | **阻塞（任务 #20）**。按需泵已落地；`syncCrypto` / `syncWasm` / `v2HostCall` 依赖 `flutter_js` 的同步返回值，无法用 SendPort 同步转发，需先把协议改成 Promise 再回归 Kuwo/QQ 加密、WASM 解密与插件加载。 |
| P1 | 字体体积 | — | **已落地（2.11）**：固定未使用的 `BEVL` 轴后，TTF 7.42→4.32MB，并新增 1.75MB WOFF2 供 WebView 注入（base64 9.9→2.3MB）。CJK 子集化按「收益为负」明确放弃。 |
| P2 | 统一 Dio 缓存头 | Mio `cors-proxy.ts:53-71` | **暂缓**：歌词已有 `LyricCacheService`（内存 160 条 + 磁盘），`getBytes` 目前无调用方，加 HTTP 缓存层属于重复缓存，收益无法覆盖回归风险。 |
| P2 | 恢复证书校验 | Mio `lib.rs:132` | **暂缓**：`badCertificateCallback = true` 是多音源兼容前提（大量第三方源证书链不完整），改成白名单会直接打断可用音源，需先建立源级别的证书故障观测。 |
| P3 | WebView 不透明化 | Mio `FullPlay.vue:617-620` | **暂缓**：`/player/full` 与歌词页的背景是可动画的模糊封面（`_BackgroundLayer` + 80px `BackdropFilter`），改不透明必须把同一背景在 WebView 内用 CSS 重绘，视觉一致性风险高于收益。 |

---

## 4. 交互与转场约定

- 转场单层、160~190ms、`transform` 为主，**不做双页 opacity 交叉淡化**（CeruMusic-Mobile `src/styles/main.css:1680-1711`、Mio `home/index.vue:6` 的 `mode="out-in"`）。
- `/player/full` 当前保留 `FadeTransition`（`app_router.dart:75-76`）：它是为了规避 AMLL 平台视图闪烁。等 P3 完成 WebView 不透明化后再改 Slide。
- 遵循 `MediaQuery.disableAnimations`：所有 Ticker / rAF / 隐式动画统一停。
- 列表不使用 CeruMusic-Mobile 的 120 条硬上限（那是 WebView DOM workaround）；Flutter `ListView.builder` + `itemExtent` 已等价，重点是修 build 内 O(n) 与重复请求。

---

## 5. 验证与验收

在 `mintmusic/` 下执行：

```bash
flutter run --release
flutter run --profile                          # DevTools frame chart: UI / raster 分离
flutter build apk --debug --split-per-abi                                      # 需显式带 --split-per-abi
flutter build apk --release --split-per-abi --obfuscate --split-debug-info=build/symbols
adb shell dumpsys gfxinfo <包名> framestats
adb shell dumpsys meminfo <包名>
```

改动涉及 `@freezed` / `@riverpod` 注解后：

```bash
dart run build_runner build --delete-conflicting-outputs
flutter analyze
flutter test
```

| 指标 | 目标 |
|---|---|
| AMLL `evaluateJavascript` 频率 | ≤1 次/秒（原约 20 次/秒） |
| 逐字高亮 | 60fps 连续，无 200ms 跳格 |
| 同时运行的歌词引擎 | 1 套 |
| UI / raster 帧耗时 | p95 < 16.7ms；切页 / 滚动 / 歌词场景 jank < 1% |
| MediaSession 广播 | ≤1 次/秒 + 状态变化时额外 1 次 |
| 播放状态落盘 | 10s 一次 + 开始播放/切歌/seek/退后台/退出时立即落盘；恢复后未起播时沿用存档进度 |
| 解码图片缓存上限 | high/medium/low = 48/24/12MB；降级后立即裁剪 |
| 本地曲库加载 | SQLite 批量读取 + payload isolate 解码，无整表 JSON |
| 下一首 URL 预取 | 最多 3 首，缓存上限 6 条、TTL 45s |
| v1/v2 JS 空闲 Timer | 0（仅 pending 时启动一次性 8ms 泵） |
| 20 分钟播放后 PSS | 无单调增长 |

> **必须在 release / profile 下测**。项目默认 `flutter run` 是 debug（JIT + assert + 大量 `print`），与 Mio/Mobile 的 release 产物不可比。

> `android/gradle.properties` 里有 `split-per-abi=true`，但 Flutter 工具不带显式 `--split-per-abi` 参数时找不到 `app-debug.apk`，会报 “Gradle build failed to produce an .apk file”（Gradle 实际已成功产出三个 ABI 包）。构建时显式加 `--split-per-abi`，或删除该属性改出 universal APK。

> 本次已实测：debug 三 ABI 分包构建成功；release 混淆 + split-debug-info 三 ABI 构建成功（arm64-v8a 44.9MB、armeabi-v7a 36.6MB、x86_64 48.0MB）。`flutter analyze lib` 无 error（362 条既有 warning/info：33 条 warning + 329 条 info，主要是 `avoid_print`）；`flutter test` 242 项全部通过。

---

## 6. 四项目能力对照

| 维度 | CeruMusic 桌面 | CeruMusic-Mobile | Mio-Music | MintMusic V2 目标 |
|---|---|---|---|---|
| UI 运行时 | Electron/Chromium | Capacitor WebView | Tauri 2 / 系统 WebView | Flutter Skia + 平台视图 |
| 播放核心 | 双 `<audio>` + 双 AudioContext | 原生插件 | Rust rodio/cpal/oboe 独立线程 | just_audio + audio_service |
| 时钟源 | JS 逐帧 | 原生 Media3 60fps | Rust 30Hz poll，5Hz 事件 | 1Hz 锚点 + WebView 60fps 插值 |
| AMLL 逐字 | 默认开 | 删除 | **默认开，仅关歌词模糊** | **默认开，受保护预算项** |
| 背景渲染 | Pixi + FBM，默认开 | 无 | 默认 0.5/30fps，可降级 | 档位 12/8/0 σ，可降级 |
| 长列表 | virtua | 120 条硬上限 | @tanstack/vue-virtual | ListView.builder + itemExtent |
| 重 I/O | Node 主进程 | Java 插件 | Rust（133 commands） | Isolate.run + SQLite/WAL；v1/v2 QuickJS 隔离化待重构 |
| Android 原生 | — | largeHeap=true | 无 largeHeap，前台 Service + 反节流 | audio_service 前台服务 |

---

## 7. 注意事项

- v1/v2 QuickJS 完整 isolate 化仍受同步宿主桥阻塞（任务 #20）；当前只做按需泵，v3 WASM 插件继续使用已有 isolate client。**AMLL WebView 逐字歌词永不作为降级对象。**
- Mio 的隐藏歌词层只是 `opacity:0` 仍挂载（`FullPlay.vue:1791`），V2 不照抄，改为直接卸载第二套引擎。
- Mio 的自动降级单向且不可恢复（`performanceMonitor.ts:118,132`），V2 保留「只降级一次」的简洁性，但把降级集合限定在歌词以外的层。
- `amll-bundle.js` 需要重新构建才能让 `entry.js` 的原生 `setAnchor` 生效；当前由 Dart 注入的 shim 兼容旧 bundle，构建后自动退出。构建命令（在 `amll_bridge/` 下，需 esbuild）：`npm run build`。
- Tauri 使用系统 WebView 的 CSS/Canvas 合成，Flutter 使用 Skia/Impeller + 平台视图；借鉴的是**预算与线程分工原则**，不是 CSS 属性本身。σ 值需按 `--enable-impeller` / `--no-enable-impeller` A/B 实测校准。
