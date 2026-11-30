import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/lyric_line.dart';
import '../services/ttml_parser.dart';
import '../../../../core/network/music_api_service.dart';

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

  Future<List<LyricLine>?> fetchTtmlLyrics(String source, String songId) async {
    final dir = _platformDirs[source];
    if (dir == null || songId.isEmpty) return null;

    // 并行请求所有镜像，取第一个成功结果。
    // 旧实现串行 for + 每镜像 2 次重试退避（1s + 2s），单次 miss 至少烧掉
    // 12s 纯 sleep；外层只有 4s 预算时后续镜像根本没机会尝试，命中率骤降。
    final completer = Completer<List<LyricLine>?>();
    var remaining = _mirrors.length;
    for (final mirror in _mirrors) {
      unawaited(
        _tryMirror(source, mirror, dir, songId).then((lines) {
          if (lines != null && !completer.isCompleted) {
            completer.complete(lines);
          }
          if (--remaining == 0 && !completer.isCompleted) {
            completer.complete(null);
          }
        }),
      );
    }
    return completer.future;
  }

  Future<List<LyricLine>?> _tryMirror(
    String source,
    String mirror,
    String dir,
    String songId,
  ) async {
    try {
      final url = '$mirror/$dir/$songId.ttml';
      final text = await _apiService.getPlainText(url);
      if (text == null || text.isEmpty || text.length < 100) return null;

      final lines = parseTtml(text);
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
