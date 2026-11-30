import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../plugin/application/music_source_manager.dart';
import '../domain/models/recognize_result.dart';

/// 听歌识曲仓库。
///
/// 与 CeruMusic 的分工一致：宿主只负责本地生成音频指纹，平台 API、
/// 签名与歌曲详情都由插件的 `recognize` action 返回，宿主不再直连网易云。
class RecognizeRepository {
  final MusicSourceManager _manager;

  RecognizeRepository(this._manager);

  Future<List<RecognizeResult>> recognize(
    String fingerprint,
    double duration, {
    String sourceId = 'wy',
  }) async {
    final raw = await _manager.recognizeWithPlugin(
      sourceId,
      fingerprint: fingerprint,
      duration: duration,
    );
    final items = _extractItems(_decode(raw));
    final results = <RecognizeResult>[];

    for (final item in items) {
      if (item is! Map) continue;
      final result = RecognizeResult.fromJson(
        _normalize(Map<String, dynamic>.from(item), sourceId),
      );
      if (result.name.isNotEmpty || result.songmid.isNotEmpty) {
        results.add(result);
      }
    }

    debugPrint('[RecognizeRepo] plugin recognize results=${results.length}');
    return results;
  }

  Map<String, dynamic> _normalize(Map<String, dynamic> json, String sourceId) {
    final album = json['album'] is Map
        ? Map<String, dynamic>.from(json['album'] as Map)
        : <String, dynamic>{};
    final duration = json['duration'];

    return <String, dynamic>{
      'songmid': json['songmid']?.toString() ??
          json['id']?.toString() ??
          json['songId']?.toString() ??
          '',
      'name': json['name']?.toString() ?? json['songName']?.toString() ?? '',
      'singer': json['singer']?.toString() ?? _artistName(json['artist'] ?? json['artists']),
      'albumName': json['albumName']?.toString() ?? album['name']?.toString() ?? '',
      'albumId': json['albumId']?.toString() ?? album['id']?.toString() ?? '',
      'source': json['source']?.toString() ?? sourceId,
      'interval': json['interval']?.toString() ??
          _formatPlayTime(duration is num ? duration : null),
      'img': json['img']?.toString() ??
          json['coverUrl']?.toString() ??
          album['picUrl']?.toString() ??
          '',
      'startTime': json['startTime'] ?? 0,
      'lrc': json['lrc']?.toString(),
      'types': json['types'] ?? const <Map<String, String>>[],
    };
  }

  dynamic _decode(dynamic raw) {
    if (raw is String && raw.isNotEmpty) {
      try {
        return jsonDecode(raw);
      } catch (_) {
        return null;
      }
    }
    return raw;
  }

  List<dynamic> _extractItems(dynamic decoded) {
    if (decoded is List) return decoded;
    if (decoded is! Map) return const <dynamic>[];

    for (final key in const ['data', 'result', 'songs', 'list']) {
      final value = decoded[key];
      if (value is List) return value;
      if (value is Map) {
        final nested = _extractItems(value);
        if (nested.isNotEmpty) return nested;
      }
    }

    if (decoded.containsKey('songmid') ||
        decoded.containsKey('name') ||
        decoded.containsKey('songName')) {
      return <dynamic>[decoded];
    }
    return const <dynamic>[];
  }

  String _artistName(dynamic value) {
    if (value == null) return '';
    if (value is String) return value;
    if (value is List) {
      return value
          .map(_artistName)
          .where((name) => name.isNotEmpty)
          .join(' / ');
    }
    if (value is Map) {
      return (value['name'] ?? value['singer'] ?? '').toString();
    }
    return value.toString();
  }

  /// 插件未给 interval 时，用 duration（毫秒）兜底成 mm:ss。
  String _formatPlayTime(num? milliseconds) {
    if (milliseconds == null || milliseconds <= 0) return '--/--';
    final totalSeconds = (milliseconds / 1000).round();
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
}
