import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/lyric_line.dart';
import '../models/song.dart';

/// 缓存的已解析歌词（简体原文 + 是否逐字）。
///
/// 参考 CeruMusic：缓存的是「解析后的结构化歌词」而不是原始文本，
/// 命中后直接渲染，不再重复走 TTML CDN + 在线请求 + 解析链路。
class CachedLyric {
  final List<LyricLine> lines;
  final bool hasYrc;

  const CachedLyric({required this.lines, required this.hasYrc});
}

/// 持久化的结构化歌词缓存：内存 LRU + 磁盘文件 + 读去重。
///
/// 缓存 key 只取 `source + id`（不含连接来源、音质），与 CeruMusic 的
/// `songCacheKey` 同思路，保证搜索结果 / 歌单 / 播放队列入口互相命中。
/// 空歌词不写缓存，避免一次网络失败导致以后永远空白。
class LyricCacheService {
  static final LyricCacheService _instance = LyricCacheService._();
  factory LyricCacheService() => _instance;
  LyricCacheService._();

  static const int _maxMemEntries = 160;
  final LinkedHashMap<String, CachedLyric> _memCache = LinkedHashMap();
  final Map<String, Future<CachedLyric?>> _pendingReads = {};
  Directory? _cacheDir;

  static String keyFor(Song song) => '${song.source ?? 'local'}::${song.id}';

  /// 同步读取内存缓存（命中即返回，无 await）。
  CachedLyric? getFromMemory(Song song) {
    final key = keyFor(song);
    final cached = _memCache.remove(key);
    if (cached != null) _memCache[key] = cached; // LRU：移到末尾
    return cached;
  }

  void _putMemory(String key, CachedLyric value) {
    _memCache.remove(key);
    _memCache[key] = value;
    while (_memCache.length > _maxMemEntries) {
      _memCache.remove(_memCache.keys.first);
    }
  }

  Future<Directory> _getCacheDir() async {
    if (_cacheDir != null && await _cacheDir!.exists()) return _cacheDir!;
    final appDir = await getApplicationCacheDirectory();
    _cacheDir = Directory('${appDir.path}/lyric_cache');
    if (!await _cacheDir!.exists()) {
      await _cacheDir!.create(recursive: true);
    }
    return _cacheDir!;
  }

  String _safeFileName(String key) =>
      key.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');

  /// 读取缓存：内存 → 磁盘。同一 key 的并发磁盘读会复用同一个 Future。
  Future<CachedLyric?> get(Song song) async {
    final key = keyFor(song);
    final mem = getFromMemory(song);
    if (mem != null) return mem;

    final pending = _pendingReads[key];
    if (pending != null) return pending;

    final future = _readDisk(key);
    _pendingReads[key] = future;
    try {
      return await future;
    } finally {
      _pendingReads.remove(key);
    }
  }

  Future<CachedLyric?> _readDisk(String key) async {
    try {
      final dir = await _getCacheDir();
      final file = File('${dir.path}/${_safeFileName(key)}.json');
      if (!await file.exists()) return null;

      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      final linesData = decoded['lines'];
      if (linesData is! List) return null;

      final lines = <LyricLine>[];
      for (final item in linesData) {
        if (item is! Map<String, dynamic>) continue;
        final wordsData = item['w'];
        if (wordsData is! List) continue;
        final words = <LyricWord>[];
        for (final w in wordsData) {
          if (w is! Map<String, dynamic>) continue;
          words.add(
            LyricWord(
              word: (w['t'] as String?) ?? '',
              startTimeMs: (w['s'] as num?)?.toInt() ?? 0,
              endTimeMs: (w['e'] as num?)?.toInt() ?? 0,
              romanWord: w['r'] as String?,
            ),
          );
        }
        if (words.isEmpty) continue;
        lines.add(
          LyricLine(
            startTimeMs: (item['s'] as num?)?.toInt() ?? 0,
            endTimeMs: (item['e'] as num?)?.toInt() ?? 0,
            words: words,
            translatedLyric: item['tl'] as String?,
            romanLyric: item['rl'] as String?,
            adLibText: item['a'] as String?,
            isBG: (item['b'] as bool?) ?? false,
            isDuet: (item['d'] as bool?) ?? false,
          ),
        );
      }
      if (lines.isEmpty) return null;

      final cached = CachedLyric(
        lines: List.unmodifiable(lines),
        hasYrc: (decoded['y'] as bool?) ?? lines.any((l) => l.isYrc),
      );
      _putMemory(key, cached);
      return cached;
    } catch (e) {
      debugPrint('[LyricCache] 读取缓存失败 $key: $e');
      return null;
    }
  }

  /// 写入缓存。空歌词不写；磁盘写入异步进行，不阻塞歌词渲染。
  void put(Song song, List<LyricLine> lines, {required bool hasYrc}) {
    if (lines.isEmpty) return;
    final key = keyFor(song);
    final cached = CachedLyric(lines: List.unmodifiable(lines), hasYrc: hasYrc);
    _putMemory(key, cached);
    unawaited(_writeDisk(key, cached));
  }

  Future<void> _writeDisk(String key, CachedLyric value) async {
    try {
      final dir = await _getCacheDir();
      final payload = <String, dynamic>{
        'y': value.hasYrc,
        'lines': [
          for (final l in value.lines)
            <String, dynamic>{
              's': l.startTimeMs,
              'e': l.endTimeMs,
              'w': [
                for (final w in l.words)
                  <String, dynamic>{
                    't': w.word,
                    's': w.startTimeMs,
                    'e': w.endTimeMs,
                    if (w.romanWord != null) 'r': w.romanWord,
                  },
              ],
              if (l.translatedLyric != null) 'tl': l.translatedLyric,
              if (l.romanLyric != null) 'rl': l.romanLyric,
              if (l.adLibText != null) 'a': l.adLibText,
              'b': l.isBG,
              'd': l.isDuet,
            },
        ],
      };
      final file = File('${dir.path}/${_safeFileName(key)}.json');
      await file.writeAsString(jsonEncode(payload), flush: false);
    } catch (e) {
      debugPrint('[LyricCache] 写入缓存失败 $key: $e');
    }
  }

  /// 使指定歌曲的缓存失效。
  void invalidate(Song song) {
    final key = keyFor(song);
    _memCache.remove(key);
    unawaited(() async {
      try {
        final dir = await _getCacheDir();
        final file = File('${dir.path}/${_safeFileName(key)}.json');
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }());
  }

  /// 清除所有歌词缓存。
  Future<void> clearAll() async {
    _memCache.clear();
    _pendingReads.clear();
    try {
      final dir = await _getCacheDir();
      if (await dir.exists()) {
        await dir.delete(recursive: true);
        await dir.create(recursive: true);
      }
    } catch (e) {
      debugPrint('[LyricCache] 清除缓存失败: $e');
    }
  }
}
