import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/l10n/app_locale.dart';
import '../../../core/l10n/han_converter.dart';
import '../../../core/l10n/l10n.dart';
import '../../settings/application/settings_providers.dart';
import '../domain/models/song.dart';
import '../domain/models/lyric_line.dart';
import '../domain/models/playback_state.dart';
import '../domain/services/lyric_parser.dart';
import '../domain/services/embedded_lyrics_extractor.dart';
import '../domain/services/ttml_db_service.dart';
import '../domain/services/lyric_cache_service.dart';
import '../../plugin/application/music_source_manager.dart';
import '../../plugin/application/plugin_providers.dart';
import 'playback_controller.dart';

/// Full-word lyric parsing scans every timestamp/tag; run it in a worker so
/// switching songs never blocks the UI isolate's frame pipeline.
Future<List<LyricLine>> _parseLyricsOffUi(String text) {
  return Isolate.run(() => parseLyricAuto(text));
}

class LyricState {
  final List<LyricLine> lines;
  final bool isLoading;
  final String? error;
  final String? currentSongId;
  final String? currentSongSource;
  final bool hasYrc;

  const LyricState({
    this.lines = const [],
    this.isLoading = false,
    this.error,
    this.currentSongId,
    this.currentSongSource,
    this.hasYrc = false,
  });

  LyricState copyWith({
    List<LyricLine>? lines,
    bool? isLoading,
    String? error,
    String? currentSongId,
    String? currentSongSource,
    bool? hasYrc,
  }) {
    return LyricState(
      lines: lines ?? this.lines,
      isLoading: isLoading ?? this.isLoading,
      error: error,
      currentSongId: currentSongId ?? this.currentSongId,
      currentSongSource: currentSongSource ?? this.currentSongSource,
      hasYrc: hasYrc ?? this.hasYrc,
    );
  }
}

class LyricController extends StateNotifier<LyricState> {
  final MusicSourceManager _musicSourceManager;
  final TtmlDbService _ttmlDbService;

  /// 持久化歌词缓存。测试中传 null 可关闭，避免影响请求次数断言。
  final LyricCacheService? _cache;

  /// 等待音源插件就绪。播放链在起播时会等 pluginInitializedProvider.future，
  /// 歌词链必须与它并行等同一个 future，否则冷启动首次加载会早于插件 host
  /// 加载完成，跳过全部 v2/LX 插件，导致歌词很慢或缺失。
  /// 由 provider 注入；测试中不注入则直接跳过。
  Future<void> Function()? ensureSourcesReady;

  int _requestId = 0;

  /// 在线歌词请求预算（与 CeruMusic 8s 等待上限接近）。
  static const Duration _lyricFetchTimeout = Duration(seconds: 12);

  /// 酷狗歌词要串行 2 跳 HTTP（lyrics.kugou.com/search → /download），
  /// 插件内部对非 200 还会重试 6 次，给更宽的预算。缓存命中后不再走这条链路。
  static const Duration _kgLyricFetchTimeout = Duration(seconds: 25);

  /// TTML CDN 是 4 镜像串行 + 重试的微噪声源，给短预算即可；
  /// 与在线歌词并行发起，超时就用在线结果，不再阻塞整条链路。
  static const Duration _ttmlFetchTimeout = Duration(seconds: 4);

  /// 进行中的歌词请求。切歌 / 页面重建会对同一首歌重复调用 loadLyrics，
  /// 必须复用同一个请求，否则后一次调用递增 _requestId 会让前一次的结果
  /// 被当成过期结果丢弃，这首歌就永远拿不到歌词（慢平台必现）。
  String? _pendingSongId;
  Future<void>? _pendingLoad;

  /// 当前歌词语言。由 [applyLyricLocale] 设置(初始值来自
  /// effectiveLyricLocaleProvider),繁体时对歌词做简->繁转换。
  AppLocale _locale = AppLocale.zhCn;

  /// 最近一次解析出的简体原始歌词行,切换语言时据此重建,
  /// 避免繁体状态下无法还原回简体。
  List<LyricLine>? _rawLines;

  LyricController(this._musicSourceManager, this._ttmlDbService, [this._cache])
    : super(const LyricState());

  /// 歌词语言变化时调用:只重跑转换,不重新拉取/解析歌词。
  void applyLyricLocale(AppLocale locale) {
    if (locale == _locale) return;
    _locale = locale;
    final raw = _rawLines;
    if (raw == null || state.currentSongId == null) return;
    state = state.copyWith(lines: _convertLines(raw));
  }

  /// 繁体语言下对歌词行做简->繁转换;简体时原样返回。
  List<LyricLine> _convertLines(List<LyricLine> lines) {
    if (_locale != AppLocale.zhTw) return lines;
    return lines.map(_convertLine).toList(growable: false);
  }

  LyricLine _convertLine(LyricLine line) {
    // 整句先转换一次(词组语境准确,如 后->後、干->乾),再按各
    // word 的字符数切片回填,逐字时间轴保持不变。
    final convertedPlain = HanConverter.s2t(line.plainText);
    return line.copyWith(
      words: _convertWordsBySlice(line.words, convertedPlain),
      translatedLyric: line.translatedLyric == null
          ? null
          : HanConverter.s2t(line.translatedLyric!),
      adLibText: line.adLibText == null
          ? null
          : HanConverter.s2t(line.adLibText!),
    );
  }

  List<LyricWord> _convertWordsBySlice(
    List<LyricWord> words,
    String convertedPlain,
  ) {
    final totalLen = words.fold<int>(0, (sum, w) => sum + w.word.length);
    // 罕见情况下(非常用字符)转换前后长度可能不一致,退化为逐词转换。
    if (totalLen != convertedPlain.length) {
      return [
        for (final w in words) w.copyWith(word: HanConverter.s2t(w.word)),
      ];
    }
    final result = <LyricWord>[];
    var offset = 0;
    for (final w in words) {
      final len = w.word.length;
      result.add(
        w.copyWith(word: convertedPlain.substring(offset, offset + len)),
      );
      offset += len;
    }
    return result;
  }

  Future<void> loadLyrics(Song? song) async {
    if (song == null) {
      debugPrint('[LyricController] song is null, clearing lyrics');
      // 播放停止时同样要让在途请求失效，避免迟到结果回填到空状态。
      _requestId++;
      _pendingSongId = null;
      _pendingLoad = null;
      _rawLines = null;
      state = const LyricState();
      return;
    }

    debugPrint(
      '[LyricController] loadLyrics called for song: ${song.title}, id: ${song.id}, source: ${song.source}',
    );

    // 同一首歌的歌词正在加载中：复用进行中的请求。
    //
    // 这里必须复用而不是「重新发起」：重新发起会递增 _requestId，
    // 前一次请求拿到结果时会被 `requestId != _requestId` 判定为过期而丢弃，
    // 于是这首歌永远拿不到歌词。慢链路（酷狗歌词要串行 2 跳 HTTP）必然踩中。
    if (_pendingSongId == song.id && _pendingLoad != null) {
      debugPrint('[LyricController] lyric load in progress, reuse pending');
      return _pendingLoad;
    }

    // 只有「当前歌曲 + 已加载完成 + 有歌词」才算就绪。
    // 切歌时 state 会被立即清空（见下方），不会把上一首的歌词误判为本首已加载。
    if (state.currentSongId == song.id &&
        state.currentSongSource == song.source &&
        state.lines.isNotEmpty &&
        !state.isLoading) {
      debugPrint('[LyricController] Same song and lyrics already loaded');
      return;
    }

    // 同步内存缓存命中：零 await、零网络，切歌回听立即出歌词。
    final memCached = _cache?.getFromMemory(song);
    if (memCached != null && memCached.lines.isNotEmpty) {
      debugPrint('[LyricController] 内存歌词缓存命中: ${song.id}');
      _rawLines = memCached.lines;
      state = LyricState(
        lines: _convertLines(memCached.lines),
        currentSongId: song.id,
        currentSongSource: song.source,
        hasYrc: memCached.hasYrc,
      );
      return;
    }

    final requestId = ++_requestId;
    // 参考 CeruMusic：切歌必须立即丢弃上一首的歌词，否则歌词页会在新歌
    // 加载期间继续渲染旧歌词数秒，表现为「串词」。渲染层通过固定挂载
    // WebView 槽位 + 加载占位浮层来避免平台视图卸载闪烁，不需要在这里
    // 用旧歌词「占位」。
    _rawLines = null;
    state = LyricState(
      lines: const [],
      isLoading: true,
      currentSongId: song.id,
      currentSongSource: song.source,
      hasYrc: false,
    );

    final pending = _loadLyrics(song, requestId);
    _pendingSongId = song.id;
    _pendingLoad = pending;
    try {
      await pending;
    } finally {
      if (identical(_pendingLoad, pending)) {
        _pendingSongId = null;
        _pendingLoad = null;
      }
    }
  }

  /// 等音源插件就绪后再发起在线歌词请求。
  ///
  /// 冷启动时插件 host 的 JS 引擎初始化是异步的；若歌词请求抢在它之前发出，
  /// v2/LX 插件分支会被整体跳过，首次播放表现为歌词又慢又缺。
  /// 播放链（playSongAt）本身就在等同一个 future，这里与它并行等待，
  /// 不会额外拉长起播时间；等插件已就绪时该 future 立即完成，零开销。
  Future<LyricResult?> _fetchOnlineWhenSourcesReady(
    Song song,
    Duration timeout,
  ) async {
    final ready = ensureSourcesReady;
    if (ready != null) {
      try {
        await ready().timeout(const Duration(seconds: 12));
      } catch (_) {
        // 插件初始化失败/超时不应阻塞歌词，继续按时序发起请求。
      }
    }
    return _musicSourceManager.getLyricResult(song).timeout(timeout);
  }

  /// 真正的歌词加载流程。[requestId] 用于丢弃过期结果。
  Future<void> _loadLyrics(Song song, int requestId) async {
    final fetchTimeout = song.source == 'kg'
        ? _kgLyricFetchTimeout
        : _lyricFetchTimeout;
    try {
      // 0. 磁盘缓存（内存命中已在 loadLyrics 同步处理）。
      //    命中后直接渲染，不再发任何网络请求。
      if (_cache != null) {
        final cached = await _cache.get(song);
        if (requestId != _requestId) return;
        if (cached != null && cached.lines.isNotEmpty) {
          debugPrint('[LyricController] 磁盘歌词缓存命中: ${song.id}');
          _rawLines = cached.lines;
          state = LyricState(
            lines: _convertLines(cached.lines),
            currentSongId: song.id,
            currentSongSource: song.source,
            hasYrc: cached.hasYrc,
          );
          return;
        }
      }

      String? lrc = song.lrc;
      String? crlyric;
      String? tlyric;
      String? rlyric;

      // 1. TTML CDN 与在线歌词并行发起（CeruMusic 的关键优化）。
      //    旧实现先 await TTML（4 镜像串行 + 每镜像 2 次重试退避，最坏 12s），
      //    再请求在线歌词，两者串行叠加，体感十几秒。这里两个 Future 在
      //    await 之前就已启动，总耗时 = max(TTML, 在线)。
      final cleanId = song.id.replaceAll('wy_', '').replaceAll('tx_', '');
      final needTtml = song.source == 'wy' || song.source == 'tx';
      final ttmlFuture = needTtml
          ? _ttmlDbService
                .fetchTtmlLyrics(song.source!, cleanId)
                .timeout(_ttmlFetchTimeout)
          : Future<List<LyricLine>?>.value(null);
      final needOnline = song.source != null && song.source != 'local';
      final onlineFuture = needOnline
          ? _fetchOnlineWhenSourcesReady(song, fetchTimeout)
          : Future<LyricResult?>.value(null);

      final List<LyricLine>? ttmlLines = await ttmlFuture.catchError(
        (_) => null,
      );
      final LyricResult? result = await onlineFuture.catchError((_) => null);
      if (requestId != _requestId) return;

      if (result != null) {
        if (result.crlyric?.trim().isNotEmpty ?? false) {
          crlyric = result.crlyric;
        }
        if ((lrc == null || lrc.isEmpty) &&
            (result.lrc?.trim().isNotEmpty ?? false)) {
          lrc = result.lrc;
        }
        tlyric = result.tlyric;
        rlyric = result.rlyric;
      } else if (song.isLocal && (lrc == null || lrc.isEmpty)) {
        try {
          lrc = await EmbeddedLyricsExtractor.extract(
            song.filePath!,
          ).timeout(_lyricFetchTimeout);
        } catch (_) {
          lrc = null;
        }
      }

      // 2. crlyric 只解析一次：既用于「在线逐字」判定，也作为候选歌词，
      //    避免旧实现为了一个 bool 判定就完整 parseLyricAuto 一遍。
      List<LyricLine>? parsedCrlyric;
      if (crlyric != null && crlyric.isNotEmpty) {
        parsedCrlyric = await _parseLyricsOffUi(crlyric);
      }

      // 3. TTML 分支 — TTML 有逐字，或在线没有逐字时用 TTML 作为基础。
      if (ttmlLines != null && ttmlLines.isNotEmpty) {
        final ttmlHasYrc = ttmlLines.any((line) => line.isYrc);
        final onlineHasYrc = parsedCrlyric?.any((line) => line.isYrc) ?? false;

        if (!onlineHasYrc || ttmlHasYrc) {
          var lines = sanitizeLyricLines(ttmlLines);
          if (tlyric != null && tlyric.isNotEmpty) {
            lines = mergeTranslation(lines, tlyric);
            lines = stripTranslationFromWords(lines);
          }
          lines = extractAdLibWords(lines);
          if (rlyric != null && rlyric.isNotEmpty) {
            lines = mergeRomanLyric(lines, rlyric);
          }

          final hasYrc = lines.any((line) => line.isYrc);
          _rawLines = lines;
          _cache?.put(song, lines, hasYrc: hasYrc);
          state = LyricState(
            lines: _convertLines(lines),
            currentSongId: song.id,
            currentSongSource: song.source,
            hasYrc: hasYrc,
          );
          return;
        }
      }

      if (requestId != _requestId) return;

      if ((lrc == null || lrc.isEmpty) &&
          (crlyric == null || crlyric.isEmpty)) {
        state = LyricState(
          error: tr('暂无歌词'),
          currentSongId: song.id,
          currentSongSource: song.source,
        );
        return;
      }

      // 4. 候选选择：优先逐字歌词，否则用第一个非空候选。
      //    crlyric 已在上面解析过，直接复用；lrc 最多解析一次。
      List<LyricLine> parsedLines = parsedCrlyric ?? const [];
      if (lrc != null && lrc.isNotEmpty && lrc != crlyric) {
        final parsedLrc = await _parseLyricsOffUi(lrc);
        if (parsedLines.isEmpty) {
          parsedLines = parsedLrc;
        } else if (!parsedLines.any((l) => l.isYrc) &&
            parsedLrc.any((l) => l.isYrc)) {
          parsedLines = parsedLrc;
        }
      }

      if (tlyric != null && tlyric.isNotEmpty) {
        parsedLines = mergeTranslation(parsedLines, tlyric);
        parsedLines = stripTranslationFromWords(parsedLines);
      }
      parsedLines = extractAdLibWords(parsedLines);
      if (rlyric != null && rlyric.isNotEmpty) {
        parsedLines = mergeRomanLyric(parsedLines, rlyric);
      }

      if (requestId != _requestId) return;

      if (parsedLines.isEmpty) {
        state = LyricState(
          error: tr('歌词解析失败'),
          currentSongId: song.id,
          currentSongSource: song.source,
        );
        return;
      }

      parsedLines = sanitizeLyricLines(parsedLines);
      final hasYrc = parsedLines.any((line) => line.isYrc);

      _rawLines = parsedLines;
      _cache?.put(song, parsedLines, hasYrc: hasYrc);
      state = LyricState(
        lines: _convertLines(parsedLines),
        currentSongId: song.id,
        currentSongSource: song.source,
        hasYrc: hasYrc,
      );
    } catch (e, stack) {
      debugPrint('[LyricController] Error loading lyrics: $e');
      debugPrint('[LyricController] Stack: $stack');
      if (requestId != _requestId) return;
      state = LyricState(
        error: tr('加载歌词失败: $e'),
        currentSongId: song.id,
        currentSongSource: song.source,
      );
    }
  }

  void clear() {
    state = const LyricState();
  }
}

final lyricControllerProvider = StateNotifierProvider<LyricController, LyricState>((
  ref,
) {
  final musicSourceManager = ref.watch(musicSourceManagerProvider);
  final ttmlDbService = ref.watch(ttmlDbServiceProvider);
  final controller = LyricController(
    musicSourceManager,
    ttmlDbService,
    LyricCacheService(),
  );
  // 与播放链共用插件就绪 future：冷启动首次歌词加载不会早于插件 host 就绪，
  // 保证 v2/LX 插件都能参与，避免首次播放歌词缺失或变慢。
  controller.ensureSourcesReady = () =>
      ref.read(pluginInitializedProvider.future);
  controller.applyLyricLocale(ref.read(effectiveLyricLocaleProvider));

  // 控制器首次创建时立即同步加载当前歌曲。
  //
  // 此前只靠下面的 ref.listen 监听「歌曲变化」，但 listen 注册时不会补发
  // 当前值；若歌词控制器在歌曲已经开始播放后才被创建（初次进入歌词页、
  // 或冷启动恢复播放），state 会停留在初始的 LyricState()：isLoading=false
  // 且 lines 为空，UI 因此在首帧闪一下「暂无歌词」，直到页面的
  // addPostFrameCallback / microtask 才发起加载。这里同步补一次，让首帧
  // 就是 isLoading=true，同时把网络请求提前到控制器创建这一刻。
  final initialSong = ref.read(playbackControllerProvider).currentSong;
  if (initialSong != null) {
    unawaited(controller.loadLyrics(initialSong));
  }

  ref.listen<PlaybackState>(playbackControllerProvider, (previous, next) {
    if (next.currentSong?.id != previous?.currentSong?.id) {
      debugPrint(
        '[LyricController] Song changed from ${previous?.currentSong?.title} to ${next.currentSong?.title}',
      );
      Future.microtask(() => controller.loadLyrics(next.currentSong));
    }
  });

  // 歌词语言(跟随界面/简体/繁体)变化时只重跑繁简转换。
  ref.listen<AppLocale>(effectiveLyricLocaleProvider, (previous, next) {
    controller.applyLyricLocale(next);
  });

  return controller;
});
