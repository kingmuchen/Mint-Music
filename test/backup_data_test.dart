import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/library/domain/models/backup_data.dart';
import 'package:mintmusic/features/library/domain/models/playlist.dart';
import 'package:mintmusic/features/library/domain/models/recently_played.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';

void main() {
  final now = DateTime(2026, 1, 2, 3, 4, 5);
  final song = Song(
    id: 'wy_123',
    title: '测试歌曲',
    artist: '测试歌手',
    album: '测试专辑',
    duration: 180000,
    source: 'wy',
  );

  BackupData makeData() => BackupData(
    version: BackupData.currentVersion,
    exportedAt: now.toIso8601String(),
    playlists: [
      Playlist(
        id: '__favorites__',
        name: '我的收藏',
        createTime: now,
        updateTime: now,
        songs: [song],
      ),
      Playlist(
        id: '123456',
        name: '我的歌单',
        createTime: now,
        updateTime: now,
        songs: [song],
      ),
    ],
    history: [RecentlyPlayedItem(song: song, playedAt: now, playCount: 3)],
  );

  test('备份数据 JSON 往返一致', () {
    final original = makeData();
    final restored = BackupData.fromJsonString(original.toJsonString());

    expect(restored.version, BackupData.currentVersion);
    expect(restored.playlists.length, 2);
    expect(restored.playlists.first.id, '__favorites__');
    expect(restored.playlists.first.songs.first.title, '测试歌曲');
    expect(restored.history.length, 1);
    expect(restored.history.first.playCount, 3);
    expect(restored.history.first.song.id, 'wy_123');
  });

  test('拒绝其他应用的备份文件', () {
    expect(
      () => BackupData.fromJsonString('{"app":"other","version":1}'),
      throwsA(isA<FormatException>()),
    );
  });

  test('拒绝不支持的版本', () {
    expect(
      () => BackupData.fromJsonString(
        '{"app":"mintmusic","version":999,"playlists":[],"history":[]}',
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('拒绝损坏的数据结构', () {
    expect(
      () => BackupData.fromJsonString(
        '{"app":"mintmusic","version":1,"playlists":"oops","history":[]}',
      ),
      throwsA(isA<FormatException>()),
    );
  });
}
