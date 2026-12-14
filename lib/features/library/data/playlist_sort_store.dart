import 'package:shared_preferences/shared_preferences.dart';

/// 歌单详情页的排序方式（字段 + 方向），按歌单 ID 分别持久化。
class PlaylistSortPreference {
  /// 排序字段标识（与 `SongSortMode.name` 对齐，但本层不依赖 presentation）。
  final String mode;

  /// true = 升序，false = 降序。
  final bool ascending;

  const PlaylistSortPreference({required this.mode, required this.ascending});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PlaylistSortPreference &&
          other.mode == mode &&
          other.ascending == ascending;

  @override
  int get hashCode => Object.hash(mode, ascending);

  @override
  String toString() => 'PlaylistSortPreference($mode, ascending: $ascending)';
}

/// 歌单排序偏好的读写。
///
/// 只保存「怎么排」，不保存排序后的歌曲顺序：自定义排序的顺序由
/// 歌单自身的 `songs` 顺序承担（拖拽后写回歌单）。
class PlaylistSortStore {
  static const String _keyPrefix = 'playlist_sort_v1:';

  String _key(String playlistId) => '$_keyPrefix$playlistId';

  Future<PlaylistSortPreference?> load(String playlistId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(_key(playlistId));
      if (stored == null || stored.isEmpty) return null;
      final parts = stored.split(':');
      final mode = parts.first.trim();
      if (mode.isEmpty) return null;
      return PlaylistSortPreference(
        mode: mode,
        ascending: parts.length < 2 || parts[1] != 'desc',
      );
    } catch (_) {
      // 读取失败时按默认排序展示，不影响使用。
      return null;
    }
  }

  Future<void> save(String playlistId, PlaylistSortPreference preference) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _key(playlistId),
        '${preference.mode}:${preference.ascending ? 'asc' : 'desc'}',
      );
    } catch (_) {
      // 写入失败时仅丢失持久化，内存状态仍然生效。
    }
  }
}
