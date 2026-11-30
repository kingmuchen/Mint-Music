import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/application/v2/v2_song_adapter.dart';

void main() {
  test('parseCategories 解析 playlists.categories 实体', () {
    final raw = jsonEncode({
      'items': [
        {
          'ref': {'providerId': 'tx', 'kind': 'playlist-category', 'id': 'hot'},
          'title': '热门',
        },
        {
          'ref': {'providerId': 'tx', 'kind': 'playlist-category', 'id': '3270'},
          'title': '门店音乐',
          'extensions': {'group': '热门', 'hot': true},
        },
      ]
    });
    final groups = V2SongAdapter.parseCategories(jsonDecode(raw), 'tx');
    expect(groups.length, 2);
    expect(groups.first.tags.first.id, 'hot');
  });

  test('parseHotCategories 只取 hot=true 的标签', () {
    final raw = {
      'items': [
        {
          'ref': {'id': 'hot'},
          'title': '热门',
        },
        {
          'ref': {'id': '3270'},
          'title': '门店音乐',
          'extensions': {'group': '热门', 'hot': true},
        },
      ]
    };
    final tags = V2SongAdapter.parseHotCategories(raw, 'tx');
    expect(tags.length, 1);
    expect(tags.first.id, '3270');
    expect(tags.first.name, '门店音乐');
  });

  test('parseCharts 解析 charts.list 实体', () {
    final raw = {
      'items': [
        {
          'ref': {'providerId': 'tx', 'kind': 'chart', 'id': '4'},
          'title': '流行指数榜',
          'chart': {'artworkUrl': 'http://example.com/a.jpg'},
        },
        {
          'ref': {'providerId': 'tx', 'kind': 'chart', 'id': '26'},
          'title': '热歌榜',
          'chart': {'artworkUrl': 'http://example.com/b.jpg'},
        },
      ]
    };
    final boards = V2SongAdapter.parseCharts(raw, 'tx');
    expect(boards.length, 2);
    // 榜单 id 要带平台前缀：详情页据此判断走 charts.getTracks
    expect(boards.first.id, 'tx_4');
    expect(boards.first.name, '流行指数榜');
    expect(boards.first.coverUrl, 'http://example.com/a.jpg');
  });

  test('parsePlaylists 解析 playlists.list / playlists.search 实体', () {
    final raw = {
      'items': [
        {
          'ref': {'providerId': 'tx', 'kind': 'playlist', 'id': '8595318353'},
          'title': '抖音流行热歌',
          'subtitle': '张大佛爷',
          'playlist': {
            'trackCount': 122,
            'description': '热门旋律',
            'author': '张大佛爷',
            'artworkUrl': 'http://example.com/c.jpg',
          },
        }
      ]
    };
    final playlists = V2SongAdapter.parsePlaylists(raw, 'tx');
    expect(playlists.length, 1);
    expect(playlists.first.id, 'tx_8595318353');
    expect(playlists.first.title, '抖音流行热歌');
    expect(playlists.first.songCount, 122);
    expect(playlists.first.coverUrl, 'http://example.com/c.jpg');
  });

  test('parseStringList 解析 search.tips 的分组结果', () {
    final raw = {
      'order': ['songs', 'artists'],
      'songs': [
        {'name': '发如雪', 'artist': {'name': '周杰伦'}},
      ],
      'artists': [
        {'name': '周杰伦'},
      ],
    };
    final list = V2SongAdapter.parseStringList(raw);
    expect(list, contains('发如雪 - 周杰伦'));
    expect(list, contains('周杰伦'));
  });

  test('parseSearchPage 把 durationMs 转成秒（避免 4983:20）', () {
    final raw = jsonEncode({
      'items': [
        {
          'ref': {'providerId': 'tx', 'kind': 'track', 'id': '0027oMO61wWi55'},
          'title': '发如雪',
          'subtitle': '周杰伦',
          'metadata': {'durationMs': 299000, 'artists': ['周杰伦']},
        }
      ]
    });
    final songs = V2SongAdapter.parseSearchPage(raw, 'tx');
    expect(songs.length, 1);
    // Song.duration 是秒；299000ms → 299s → displayDuration "4:59"
    expect(songs.first.duration, 299);
    expect(songs.first.displayDuration, '4:59');
  });

  test('parseArtwork 解析纯字符串/对象返回值', () {
    expect(V2SongAdapter.parseArtwork('"https://img.example.com/x.jpg"'),
        'https://img.example.com/x.jpg');
    expect(
        V2SongAdapter.parseArtwork('{"url":"https://img.example.com/y.jpg"}'),
        'https://img.example.com/y.jpg');
  });
}
