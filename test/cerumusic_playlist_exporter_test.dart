import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/library/utils/cerumusic_playlist_exporter.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';

void main() {
  test('未知 hash 不写入导出数据，避免 CeruMusic 缓存 key 碰撞', () {
    final a = Song(
      id: 'tx_001w24Dl03KSqt',
      title: '循迹',
      artist: '王铮亮',
      album: '专辑',
      duration: 268000,
      source: 'tx',
    );
    final b = Song(
      id: 'tx_003N2hzR4511Hh',
      title: '失控',
      artist: '井迪',
      album: '专辑',
      duration: 255000,
      source: 'tx',
      hash: '',
    );

    final exported = CeruMusicPlaylistExporter.buildSongs([a, b]);

    expect(exported[0]['songmid'], '001w24Dl03KSqt');
    expect(exported[1]['songmid'], '003N2hzR4511Hh');
    expect(exported[0].containsKey('hash'), isFalse);
    expect(exported[1].containsKey('hash'), isFalse);

    // 复现 CeruMusic 的 songCacheKey([provider, hash ?? songmid])。
    final keys = exported
        .map((s) => jsonEncode([s['source'], s['hash'] ?? s['songmid']]))
        .toSet();
    expect(keys.length, 2);
  });

  test('保留 lx 元数据中的 songId / 音质信息', () {
    final song = Song(
      id: 'tx_001QJyJ32zybEe',
      title: '句号',
      artist: 'G.E.M.邓紫棋',
      album: '摩天动物园',
      duration: 235000,
      source: 'tx',
      lx: {
        'songId': '123456789',
        'songmid': 'tx_001QJyJ32zybEe',
        'hash': 'tx_abc123',
        'types': ['128k', '320k'],
        '_types': {'320k': {'size': '9.8M'}},
        'typeUrl': {'320k': 'https://example.com/a.m4a'},
      },
    );

    final exported = CeruMusicPlaylistExporter.buildSong(song);

    expect(exported['songId'], '123456789');
    expect(exported['hash'], 'abc123');
    expect(exported['songmid'], '001QJyJ32zybEe');
    expect(exported['types'], ['128k', '320k']);
    expect((exported['_types'] as Map)['320k']['size'], '9.8M');
    expect((exported['typeUrl'] as Map)['320k'], 'https://example.com/a.m4a');
  });

  test('酷狗以 hash 作为 id，导出到 hash 字段', () {
    final song = Song(
      id: 'kg_C4E1C7F09B6A87347579332A4FA9186B',
      title: '测试',
      artist: '歌手',
      album: '专辑',
      duration: 200000,
      source: 'kg',
    );

    final exported = CeruMusicPlaylistExporter.buildSong(song);

    expect(exported['songmid'], '');
    expect(exported['hash'], 'C4E1C7F09B6A87347579332A4FA9186B');
  });
}
