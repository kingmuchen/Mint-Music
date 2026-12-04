import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/library/data/backup_merge.dart';
import 'package:mintmusic/features/library/domain/models/playlist.dart';
import 'package:mintmusic/features/library/domain/models/recently_played.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';

void main() {
  final base = DateTime(2026, 1, 1);
  final later = DateTime(2026, 2, 1);

  Song song(String id) => Song(
    id: id,
    title: id,
    artist: '歌手',
    album: '专辑',
    duration: 1000,
  );

  Playlist playlist(String id, List<Song> songs, {DateTime? time}) => Playlist(
    id: id,
    name: id,
    createTime: base,
    updateTime: time ?? base,
    songs: songs,
  );

  group('歌单合并', () {
    test('合并不丢失现有歌单，并补充备份中的新歌单与歌曲', () {
      final current = [
        playlist('__favorites__', [song('a')]),
        playlist('p1', [song('a'), song('b')]),
      ];
      final backup = [
        playlist('__favorites__', [song('a'), song('c')]),
        playlist('p1', [song('c')]),
        playlist('p2', [song('d')]),
      ];

      final result = mergeBackupPlaylists(current, backup);

      expect(result.length, 3);
      expect(result.where((p) => p.id == '__favorites__').length, 1);
      expect(result.first.songs.map((s) => s.id), ['a', 'c']);
      expect(result[1].songs.map((s) => s.id), ['a', 'b', 'c']);
      expect(result[2].id, 'p2');
    });

    test('覆盖模式仅保留备份内容且仍保证收藏歌单存在', () {
      final backup = [playlist('p1', [song('a')])];

      final result = mergeBackupPlaylists(const [], backup);

      expect(result.length, 2);
      expect(result.first.id, '__favorites__');
      expect(result[1].id, 'p1');
    });
  });

  group('播放历史合并', () {
    test('按歌曲去重，播放次数取大值、时间取新值并倒序排列', () {
      final current = [
        RecentlyPlayedItem(song: song('a'), playedAt: base, playCount: 2),
        RecentlyPlayedItem(song: song('b'), playedAt: base, playCount: 1),
      ];
      final backup = [
        RecentlyPlayedItem(song: song('a'), playedAt: later, playCount: 1),
        RecentlyPlayedItem(song: song('c'), playedAt: later, playCount: 4),
      ];

      final result = mergeBackupHistory(current, backup);

      expect(result.length, 3);
      expect(result.map((h) => h.song.id), ['a', 'c', 'b']);
      expect(result.first.playedAt, later);
      expect(result.first.playCount, 2);
    });

    test('历史上限为 100 条', () {
      final items = List.generate(
        120,
        (i) => RecentlyPlayedItem(
          song: song('s$i'),
          playedAt: base.add(Duration(minutes: i)),
        ),
      );

      final result = mergeBackupHistory(const [], items);

      expect(result.length, 100);
      expect(result.first.song.id, 's119');
    });
  });
}
