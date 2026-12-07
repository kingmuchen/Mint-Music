import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/local/application/local_providers.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';

Song _song(
  String id, {
  required String title,
  String artist = '未知艺术家',
  String album = '未知专辑',
  int duration = 0,
  int? dateAdded,
}) {
  return Song(
    id: id,
    title: title,
    artist: artist,
    album: album,
    duration: duration,
    dateAdded: dateAdded,
  );
}

void main() {
  final songs = [
    _song('a', title: 'beta', artist: 'B', duration: 200, dateAdded: 2000),
    _song('b', title: 'alpha', artist: 'A', duration: 100, dateAdded: 1000),
    _song('c', title: 'gamma', artist: 'C', duration: 300), // 缺失日期
  ];

  test('按名称升序 / 降序', () {
    expect(
      sortLocalSongs(songs, const LocalSort(by: LocalSortBy.title, desc: false))
          .map((s) => s.title)
          .toList(),
      ['alpha', 'beta', 'gamma'],
    );
    expect(
      sortLocalSongs(songs, const LocalSort(by: LocalSortBy.title, desc: true))
          .map((s) => s.title)
          .toList(),
      ['gamma', 'beta', 'alpha'],
    );
  });

  test('按添加日期排序，缺失值始终排在末尾且不随降序翻转', () {
    expect(
      sortLocalSongs(songs, const LocalSort(by: LocalSortBy.addedAt, desc: false))
          .map((s) => s.id)
          .toList(),
      ['b', 'a', 'c'],
    );
    expect(
      sortLocalSongs(songs, const LocalSort(by: LocalSortBy.addedAt, desc: true))
          .map((s) => s.id)
          .toList(),
      ['a', 'b', 'c'],
    );
  });

  test('按歌手 / 时长升降序', () {
    expect(
      sortLocalSongs(songs, const LocalSort(by: LocalSortBy.artist, desc: false))
          .map((s) => s.id)
          .toList(),
      ['b', 'a', 'c'],
    );
    expect(
      sortLocalSongs(songs, const LocalSort(by: LocalSortBy.duration, desc: true))
          .map((s) => s.id)
          .toList(),
      ['c', 'a', 'b'],
    );
  });

  test('Song JSON 兼容旧数据（无 dateAdded）', () {
    final old = Song.fromJson({
      'id': 'old',
      'title': 'old song',
      'artist': 'x',
      'album': 'y',
      'duration': 100,
    });
    expect(old.dateAdded, isNull);
    expect(
      Song.fromJson(old.toJson()).dateAdded,
      isNull,
    );
  });
}
