import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';
import 'package:mintmusic/features/plugin/application/v2/v2_song_adapter.dart';

/// 发现页（歌单 / 排行榜）与播放页歌词的宿主侧适配修复：
///  1. 歌单卡片「N 首歌曲」：酷狗/咪咕的列表接口不返回歌曲数；
///  2. 排行榜点进去：榜单 id 不是歌单 id，要能识别平台并走 charts.getTracks；
///  3. 网易云分类歌单封面：链式图片参数把图缩到 140x140，显示模糊；
///  4. 酷狗歌词：歌词接口需要歌名 + 毫秒级时长。
void main() {
  group('歌单歌曲数', () {
    test('网易云 trackCount', () {
      final list = V2SongAdapter.parsePlaylists({
        'items': [
          {
            'ref': {'id': '1', 'providerId': 'wy'},
            'title': '歌单',
            'playlist': {'trackCount': 88},
          },
        ],
      }, 'wy');
      expect(list.single.songCount, 88);
    });

    test('酷狗 song_count', () {
      final list = V2SongAdapter.parsePlaylists({
        'items': [
          {
            'ref': {'id': 'id_9949562', 'providerId': 'kg'},
            'title': '酷狗歌单',
            'playlist': {'song_count': 120},
          },
        ],
      }, 'kg');
      expect(list.single.songCount, 120);
    });

    test('咪咕 musicNum', () {
      final list = V2SongAdapter.parsePlaylists({
        'items': [
          {
            'ref': {'id': '234332718', 'providerId': 'mg'},
            'title': '咪咕歌单',
            'playlist': {'musicNum': 137},
          },
        ],
      }, 'mg');
      expect(list.single.songCount, 137);
    });

    test('插件自定义字段名 songCount / count / total 也能识别', () {
      for (final key in ['songCount', 'count', 'total']) {
        final list = V2SongAdapter.parsePlaylists({
          'items': [
            {
              'ref': {'id': 'x', 'providerId': 'kw'},
              'title': '歌单',
              'playlist': {key: 42},
            },
          ],
        }, 'kw');
        expect(list.single.songCount, 42, reason: '字段 $key 应被识别');
      }
    });

    test('metadata 里的数量也能识别', () {
      final list = V2SongAdapter.parsePlaylists({
        'items': [
          {
            'ref': {'id': 'x', 'providerId': 'tx'},
            'title': '歌单',
            'metadata': {'trackCount': 7},
          },
        ],
      }, 'tx');
      expect(list.single.songCount, 7);
    });

    test('确实没有数量时返回 0（交给宿主按需补数）', () {
      final list = V2SongAdapter.parsePlaylists({
        'items': [
          {
            'ref': {'id': 'x', 'providerId': 'mg'},
            'title': '歌单',
            'playlist': {'artworkUrl': 'https://example.com/a.jpg'},
          },
        ],
      }, 'mg');
      expect(list.single.songCount, 0);
    });
  });

  group('排行榜', () {
    test('榜单 id 带平台前缀，便于详情页识别平台', () {
      final boards = V2SongAdapter.parseCharts({
        'items': [
          {
            'ref': {'id': '4', 'providerId': 'tx'},
            'title': '巅峰榜',
            'chart': {'artworkUrl': 'https://example.com/a.jpg'},
          },
        ],
      }, 'tx');
      expect(boards.single.id, 'tx_4');
      expect(boards.single.source, 'tx');
    });

    test('没有 providerId 时用来源兜底', () {
      final boards = V2SongAdapter.parseCharts({
        'items': [
          {'ref': {'id': '12'}, 'title': '榜单'},
        ],
      }, 'kw');
      expect(boards.single.id, 'kw_12');
    });
  });

  group('封面 URL 规范化', () {
    test('网易云链式图片参数换成标准 param=1024y1024', () {
      const raw =
          'http://p1.music.126.net/8HgcajcZT9jYYxjE3o0xIg==/109951172977541110.jpg'
          '?imageView=1&thumbnail=800y800&enlarge=1'
          '|imageView=1&watermark&type=1&image=xxx&dx=0&dy=0'
          '|imageView=1&thumbnail=140y140';
      expect(
        V2SongAdapter.normalizeArtworkUrl(raw),
        'http://p1.music.126.net/8HgcajcZT9jYYxjE3o0xIg==/109951172977541110.jpg'
        '?param=1024y1024',
      );
    });

    test('网易云无参数的原图也统一加上 param', () {
      expect(
        V2SongAdapter.normalizeArtworkUrl(
          'http://p1.music.126.net/abc/109951172977541110.jpg',
        ),
        'http://p1.music.126.net/abc/109951172977541110.jpg?param=1024y1024',
      );
    });

    test('其它平台的封面 URL 原样返回', () {
      const raw = 'https://d.musicapp.migu.cn/data/oss/abc.jpeg?x=1';
      expect(V2SongAdapter.normalizeArtworkUrl(raw), raw);
      expect(V2SongAdapter.normalizeArtworkUrl(null), isNull);
      expect(V2SongAdapter.normalizeArtworkUrl(''), '');
    });
  });

  group('歌词引用', () {
    Song kgSong() => const Song(
          id: 'kg_8C5E1A3C',
          title: '晴天',
          artist: '周杰伦',
          album: '叶惠美',
          duration: 269,
          source: 'kg',
          hash: '8C5E1A3C',
          pluginResource: {
            'providerId': 'kg',
            'kind': 'track',
            'id': '8C5E1A3C',
            'scope': 'provider',
            'data': {
              'song': {'songmid': '8C5E1A3C', 'hash': '8C5E1A3C', 'name': '晴天'},
            },
          },
        );

    test('酷狗保留歌曲信息并补齐毫秒级时长', () {
      final ref = V2SongAdapter.buildLyricTrackRef(kgSong(), sourceId: 'kg');
      final song = (ref['data'] as Map)['song'] as Map;
      expect(song['hash'], '8C5E1A3C');
      expect(song['name'], '晴天');
      // 酷狗歌词接口的 timelength 是毫秒
      expect(song['_interval'], 269000);
      expect(song['interval'], '4:29');
    });

    test('其它平台仍然只传精简引用（避免插件用残缺数据覆盖缓存）', () {
      const song = Song(
        id: 'tx_1',
        title: '歌',
        artist: '人',
        album: '碟',
        duration: 200,
        source: 'tx',
        pluginResource: {
          'providerId': 'tx',
          'kind': 'track',
          'id': '1',
          'data': {
            'song': {'songmid': '1'},
          },
        },
      );
      final ref = V2SongAdapter.buildLyricTrackRef(song, sourceId: 'tx');
      expect(ref.containsKey('data'), isFalse);
      expect(ref['id'], '1');
    });

    test('时长换算：秒 → 分:秒（不是 0:00）', () {
      final songs = V2SongAdapter.parseSearchPage(
        '{"items":[{"ref":{"id":"1","providerId":"wy"},"title":"歌",'
        '"metadata":{"durationMs":269000,"album":{"title":"碟"}}}]}',
        'wy',
      );
      final song = songs.single;
      expect(song.duration, 269);
      final legacy = (song.pluginResource!['data'] as Map)['song'] as Map;
      expect(legacy['interval'], '4:29');
      expect(legacy['_interval'], 269000);
    });
  });
}
