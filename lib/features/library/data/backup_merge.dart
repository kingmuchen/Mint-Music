import 'dart:math';

import '../domain/models/playlist.dart';
import '../domain/models/recently_played.dart';
import '../../player/domain/models/song.dart';

/// 「我的收藏」在歌单列表中的固定 id。
const backupFavoritesId = '__favorites__';

/// 播放历史上限，与 RecentlyPlayedRepository 保持一致。
const backupMaxHistoryItems = 100;

/// 按歌单 id 合并；同 id 的歌单合并歌曲（按 Song.id 去重，现有版本优先）。
/// 始终保证「我的收藏」存在且只有一份。
/// 传空 [current] 即为覆盖模式。
List<Playlist> mergeBackupPlaylists(
  List<Playlist> current,
  List<Playlist> incoming,
) {
  final result = List<Playlist>.from(current);
  for (final backup in incoming) {
    final index = result.indexWhere((p) => p.id == backup.id);
    if (index < 0) {
      result.add(backup);
      continue;
    }
    final existing = result[index];
    final songs = List<Song>.from(existing.songs);
    final songIds = songs.map((s) => s.id).toSet();
    for (final song in backup.songs) {
      if (songIds.add(song.id)) songs.add(song);
    }
    result[index] = existing.copyWith(
      songs: songs,
      updateTime: existing.updateTime.isAfter(backup.updateTime)
          ? existing.updateTime
          : backup.updateTime,
      coverImgUrl:
          existing.coverImgUrl.isEmpty ? backup.coverImgUrl : existing.coverImgUrl,
      meta: existing.meta.isEmpty ? backup.meta : existing.meta,
    );
  }
  if (!result.any((p) => p.id == backupFavoritesId)) {
    final now = DateTime.now();
    result.insert(
      0,
      Playlist(
        id: backupFavoritesId,
        name: '我的收藏',
        description: '收藏的歌曲',
        createTime: now,
        updateTime: now,
      ),
    );
  }
  return result;
}

/// 按歌曲 id 合并历史：播放次数取较大值，时间取较新值，
/// 按最近播放时间倒序，最多 100 条。传空 [current] 即为覆盖模式。
List<RecentlyPlayedItem> mergeBackupHistory(
  List<RecentlyPlayedItem> current,
  List<RecentlyPlayedItem> incoming,
) {
  final merged = <String, RecentlyPlayedItem>{};
  for (final item in [...current, ...incoming]) {
    final existing = merged[item.song.id];
    if (existing == null) {
      merged[item.song.id] = item;
      continue;
    }
    final newer = item.playedAt.isAfter(existing.playedAt) ? item : existing;
    merged[item.song.id] = newer.copyWith(
      playCount: max(existing.playCount, item.playCount),
    );
  }
  final list = merged.values.toList()
    ..sort((a, b) => b.playedAt.compareTo(a.playedAt));
  return list.length > backupMaxHistoryItems
      ? list.sublist(0, backupMaxHistoryItems)
      : list;
}
