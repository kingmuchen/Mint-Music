import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/library/application/playlist_providers.dart';
import 'package:mintmusic/features/library/data/playlist_repository.dart';
import 'package:mintmusic/features/library/domain/models/playlist.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';
import 'package:shared_preferences/shared_preferences.dart';

Song _song(String id) => Song(
  id: id,
  title: id,
  artist: '歌手',
  album: '专辑',
  duration: 100,
);

const _now = '2026-01-01T00:00:00.000';

Map<String, dynamic> _playlistJson(String id, List<Song> songs) => {
  'id': id,
  'name': '测试歌单',
  'createTime': _now,
  'updateTime': _now,
  'songs': songs.map((s) => s.toJson()).toList(),
};

void _seed(List<Song> songs) {
  SharedPreferences.setMockInitialValues({
    'playlists': jsonEncode([
      {
        'id': '__favorites__',
        'name': '我的收藏',
        'createTime': _now,
        'updateTime': _now,
      },
      _playlistJson('p1', songs),
    ]),
  });
}

class _CountingRepo extends PlaylistRepository {
  int saves = 0;

  @override
  Future<void> savePlaylists(List<Playlist> playlists) async {
    saves++;
    await super.savePlaylists(playlists);
  }
}

void main() {
  test('批量导入按平台返回顺序追加，不再倒序', () async {
    _seed([_song('existing')]);
    final repo = PlaylistRepository();
    final added = await repo.addSongsToPlaylist(
      'p1',
      [_song('a'), _song('b'), _song('c')],
    );
    expect(added, 3);
    final playlist = (await repo.loadPlaylists()).firstWhere((p) => p.id == 'p1');
    expect(
      playlist.songs.map((s) => s.id).toList(),
      ['existing', 'a', 'b', 'c'],
    );
  });

  test('批量导入一次写盘，逐首添加会写 N 次', () async {
    _seed([]);
    final repo = _CountingRepo();
    await repo.addSongsToPlaylist(
      'p1',
      List.generate(20, (i) => _song('s$i')),
    );
    expect(repo.saves, 1, reason: '整批导入只能写一次歌单库，否则会卡顿并先显示一首');
  });

  test('批量导入对歌单内已有的歌曲去重', () async {
    _seed([_song('a')]);
    final repo = PlaylistRepository();
    final added = await repo.addSongsToPlaylist(
      'p1',
      [_song('a'), _song('b'), _song('b'), _song('c')],
    );
    expect(added, 2);
    final playlist = (await repo.loadPlaylists()).firstWhere((p) => p.id == 'p1');
    expect(playlist.songs.map((s) => s.id).toList(), ['a', 'b', 'c']);
  });

  test('PlaylistsNotifier 批量加歌一次刷新且顺序正确', () async {
    _seed([]);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final added = await container
        .read(playlistsProvider.notifier)
        .addSongsToPlaylist('p1', [_song('a'), _song('b')]);
    expect(added, 2);
    final playlists = await container.read(playlistsProvider.future);
    expect(
      playlists.firstWhere((p) => p.id == 'p1').songs.map((s) => s.id).toList(),
      ['a', 'b'],
    );
  });

  test('单曲添加仍保持新歌置顶', () async {
    _seed([_song('old')]);
    final repo = PlaylistRepository();
    await repo.addSongToPlaylist('p1', _song('new'));
    final playlist = (await repo.loadPlaylists()).firstWhere((p) => p.id == 'p1');
    expect(playlist.songs.map((s) => s.id).toList(), ['new', 'old']);
  });
}
