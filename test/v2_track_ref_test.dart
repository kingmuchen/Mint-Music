import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';
import 'package:mintmusic/features/plugin/application/v2/v2_song_adapter.dart';

void main() {
  test('历史数据 Song.id 的来源前缀会被去掉（tx）', () {
    final song = Song(
      id: 'tx_0027oMO61wWi55',
      title: '发如雪',
      artist: '周杰伦',
      album: '',
      duration: 299000,
      source: 'tx',
    );
    final ref = V2SongAdapter.buildTrackRef(song, sourceId: 'tx');
    expect(ref['id'], '0027oMO61wWi55');
    final s = ref['data']['song'] as Map<String, dynamic>;
    expect(s['songmid'], '0027oMO61wWi55');
    expect(s['source'], 'tx');
  });

  test('TrackRef 带 query/request 兼容字段（澜音 resolve 读取）', () {
    final song = Song(
      id: 'tx_0027oMO61wWi55',
      title: '发如雪',
      artist: '周杰伦',
      album: '',
      duration: 299000,
      source: 'tx',
    );
    final ref = V2SongAdapter.buildTrackRef(song, sourceId: 'tx');
    expect(ref['query'], '发如雪');
    expect(ref['request']['query'], '发如雪');
    expect(ref['data']['query'], '发如雪');
  });

  test('已有 pluginResource 也会被补上 query/request 兼容字段', () {
    final song = Song(
      id: 'tx_0027oMO61wWi55',
      title: '发如雪',
      artist: '周杰伦',
      album: '',
      duration: 299000,
      source: 'tx',
      pluginResource: <String, dynamic>{
        'providerId': 'tx',
        'kind': 'track',
        'id': '0027oMO61wWi55',
        'data': <String, dynamic>{
          'song': <String, dynamic>{'songmid': '0027oMO61wWi55'},
        },
      },
    );
    final ref = V2SongAdapter.buildTrackRef(song, sourceId: 'tx');
    expect(ref['query'], '发如雪');
    expect(ref['request']['query'], '发如雪');
    expect(ref['data']['query'], '发如雪');
  });

  test('酷狗用 hash 标识，且去掉 kg_ 前缀', () {
    final song = Song(
      id: 'kg_1F7E7659B9FFF4FB6F71562A61BBC25F',
      title: '发如雪',
      artist: '周杰伦',
      album: '',
      duration: 0,
      source: 'kg',
    );
    final ref = V2SongAdapter.buildTrackRef(song, sourceId: 'kg');
    expect(ref['id'], '1F7E7659B9FFF4FB6F71562A61BBC25F');
    final s = ref['data']['song'] as Map<String, dynamic>;
    expect(s['hash'], '1F7E7659B9FFF4FB6F71562A61BBC25F');
    expect(s['songmid'], '');
  });
}
