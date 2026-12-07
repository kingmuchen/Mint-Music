import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/lyric_line.dart';
import '../services/ttml_parser.dart';
import '../../../../core/network/music_api_service.dart';

/// 顶层函数供 `compute` 使用：实例方法里的闭包会把 `TtmlDbService`
/// （内含 Dio / HttpClient）一并带进 isolate，属于不可发送对象。
List<LyricLine> _parseTtmlOffUi(String text) => parseTtml(text);

class TtmlDbService {
  final MusicApiService _apiService = MusicApiService();

  /// AMLL 逐字歌词数据库（GitHub: amll-dev/amll-ttml-db）。
  ///
  /// 目录按平台分：`ncm-lyrics` = 网易、`qq-lyrics` = QQ。
  ///
  /// 旧域名 `amll-ttml-db.stevexmh.net` 已被 Cloudflare 拦截（一律 403），
  /// 这里改用 jsDelivr / GitHub Raw 镜像，并按顺序回退。
  static const List<String> _mirrors = [
    'https://cdn.jsdelivr.net/gh/amll-dev/amll-ttml-db@main',
    'https://fastly.jsdelivr.net/gh/amll-dev/amll-ttml-db@main',
    'https://testingcf.jsdelivr.net/gh/amll-dev/amll-ttml-db@main',
    'https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main',
  ];

  static const Map<String, String> _platformDirs = {
    'wy': 'ncm-lyrics',
    'tx': 'qq-lyrics',
  };

  /// 镜像错峰间隔：给首选 CDN 一个先手机会，未命中再逐个补位。
  static const int _mirrorStaggerMs = 220;

  Future<List<LyricLine>?> fetchTtmlLyrics(String source, String songId) async {
    final dir = _platformDirs[source];
    if (dir == null || songId.isEmpty) return null;

    // 错峰竞速：首个镜像立即请求，其余每隔 [_mirrorStaggerMs] 依次启动。
    // jsDelivr 通常 100~300ms 内命中，命中后其余镜像和定时器全部取消，
    // 每首歌从固定 4 份并发请求降到 1~2 份（省流量、省电、降低低端机
    // 同时解析多个 CDN 连接的抖动）。
    final completer = Completer<List<LyricLine>?>();
    final cancelToken = CancelToken();
    final timers = <Timer>[];
    var remaining = _mirrors.length;

    void finish(List<LyricLine>? lines) {
      if (completer.isCompleted) return;
      for (final t in timers) {
        t.cancel();
      }
      timers.clear();
      cancelToken.cancel('TTML lookup resolved');
      completer.complete(lines);
    }

    Future<void> startMirror(String mirror) async {
      if (completer.isCompleted) return;
      List<LyricLine>? lines;
      try {
        lines = await _tryMirror(source, mirror, dir, songId, cancelToken);
      } catch (_) {
        lines = null;
      }
      if (lines != null) {
        finish(lines);
        return;
      }
      if (completer.isCompleted) return;
      if (--remaining == 0) finish(null);
    }

    for (var i = 0; i < _mirrors.length; i++) {
      final mirror = _mirrors[i];
      if (i == 0) {
        unawaited(startMirror(mirror));
      } else {
        timers.add(
          Timer(
            Duration(milliseconds: _mirrorStaggerMs * i),
            () => unawaited(startMirror(mirror)),
          ),
        );
      }
    }
    return completer.future;
  }

  Future<List<LyricLine>?> _tryMirror(
    String source,
    String mirror,
    String dir,
    String songId,
    CancelToken cancelToken,
  ) async {
    try {
      final url = '$mirror/$dir/$songId.ttml';
      final text = await _apiService.getPlainText(
        url,
        cancelToken: cancelToken,
      );
      if (text == null || text.isEmpty || text.length < 100) return null;

      final lines = await compute(_parseTtmlOffUi, text);
      if (lines.isEmpty) return null;

      debugPrint(
        '[TtmlDbService] $source/$songId 命中 ${lines.length} 行'
        '（$mirror）',
      );
      return lines;
    } catch (e) {
      debugPrint('[TtmlDbService] $mirror/$dir/$songId 失败: $e');
      return null;
    }
  }
}

final ttmlDbServiceProvider = Provider<TtmlDbService>((ref) {
  return TtmlDbService();
});
