import 'dart:convert';

import 'playlist.dart';
import 'recently_played.dart';

/// 备份文件的顶层结构：
/// 所有本地歌单（含「我的收藏」）+ 播放历史。
class BackupData {
  static const String appId = 'mintmusic';
  static const int currentVersion = 1;

  final int version;
  final String exportedAt;
  final List<Playlist> playlists;
  final List<RecentlyPlayedItem> history;

  const BackupData({
    required this.version,
    required this.exportedAt,
    required this.playlists,
    required this.history,
  });

  Map<String, dynamic> toJson() => {
    'app': appId,
    'version': version,
    'exportedAt': exportedAt,
    'playlists': playlists.map((p) => p.toJson()).toList(),
    'history': history.map((h) => h.toJson()).toList(),
  };

  String toJsonString() => jsonEncode(toJson());

  factory BackupData.fromJson(Map<String, dynamic> json) {
    if (json['app'] != appId) {
      throw const FormatException('不是薄荷音乐备份文件');
    }
    final version = json['version'];
    if (version is! int || version < 1 || version > currentVersion) {
      throw const FormatException('备份文件版本不受支持');
    }
    final playlistsRaw = json['playlists'];
    final historyRaw = json['history'];
    if (playlistsRaw is! List || historyRaw is! List) {
      throw const FormatException('备份文件数据格式不正确');
    }
    try {
      return BackupData(
        version: version,
        exportedAt: json['exportedAt']?.toString() ?? '',
        playlists: playlistsRaw
            .map((e) => Playlist.fromJson(e as Map<String, dynamic>))
            .toList(),
        history: historyRaw
            .map((e) =>
                RecentlyPlayedItem.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
    } catch (e) {
      throw FormatException('备份文件数据损坏：$e');
    }
  }

  factory BackupData.fromJsonString(String source) {
    final decoded = jsonDecode(source);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('备份文件不是有效的 JSON 对象');
    }
    return BackupData.fromJson(decoded);
  }
}
