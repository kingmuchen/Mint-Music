import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/player/application/lyric_controller.dart';
import 'package:mintmusic/features/player/domain/models/lyric_line.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';
import 'package:mintmusic/features/player/domain/services/lyric_cache_service.dart';
import 'package:mintmusic/features/player/domain/services/ttml_db_service.dart';
import 'package:mintmusic/features/plugin/application/music_source_manager.dart';

/// 歌词加载的竞态回归。
///
/// 切歌 / 页面重建会对同一首歌重复调用 loadLyrics。旧实现里
/// state.lines 在加载期间保留的是「上一首歌」的歌词，而 currentSongId
/// 已经换成本首歌，于是第二次调用命中「Same song and lyrics already
/// loaded」直接返回，并递增 _requestId —— 前一次请求拿到结果时被
/// `requestId != _requestId` 判定为过期丢弃，这首歌就永远拿不到歌词。
/// 慢链路（酷狗歌词要串行 2 跳 HTTP）必然踩中。
class _FakeManager implements MusicSourceManager {
  _FakeManager(this.handler);

  final Future<LyricResult?> Function(Song song) handler;
  int calls = 0;

  @override
  Future<LyricResult?> getLyricResult(Song song) {
    calls++;
    return handler(song);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _kgSong = Song(
  id: 'kg_C4E1C7F09B6A87347579332A4FA9186B',
  title: '主角',
  artist: '周杰伦',
  album: '魔杰座',
  duration: 240,
  source: 'kg',
  hash: 'C4E1C7F09B6A87347579332A4FA9186B',
);

void main() {
  test('慢平台重复触发 loadLyrics 只发一次请求且不丢结果', () async {
    final fake = _FakeManager((song) async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      return const LyricResult(lrc: '[00:00.00]主角');
    });
    final controller = LyricController(fake, TtmlDbService());

    final futures = <Future<void>>[];
    for (var i = 0; i < 4; i++) {
      futures.add(controller.loadLyrics(_kgSong));
    }
    await Future.wait(futures);

    expect(fake.calls, 1, reason: '同一首歌的重复调用应复用同一个请求');
    expect(controller.state.currentSongId, _kgSong.id);
    expect(controller.state.lines, isNotEmpty, reason: '歌词不应被丢弃');
    expect(controller.state.error, isNull);
  });

  test('加载完成后重复调用不会重新请求', () async {
    final fake = _FakeManager((song) async {
      return const LyricResult(lrc: '[00:00.00]主角');
    });
    final controller = LyricController(fake, TtmlDbService());

    await controller.loadLyrics(_kgSong);
    await controller.loadLyrics(_kgSong);
    await controller.loadLyrics(_kgSong);

    expect(fake.calls, 1);
    expect(controller.state.lines, isNotEmpty);
  });

  test('切到另一首歌会重新加载', () async {
    final fake = _FakeManager((song) async {
      return LyricResult(lrc: '[00:00.00]${song.title}');
    });
    final controller = LyricController(fake, TtmlDbService());

    await controller.loadLyrics(_kgSong);
    const other = Song(
      id: 'kg_OTHER',
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      duration: 269,
      source: 'kg',
    );
    await controller.loadLyrics(other);

    expect(fake.calls, 2);
    expect(controller.state.currentSongId, 'kg_OTHER');
  });

  test('切歌时立即清空上一首歌词，避免歌词页串词', () async {
    final fake = _FakeManager((song) async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return LyricResult(lrc: '[00:00.00]${song.title}');
    });
    final controller = LyricController(fake, TtmlDbService());

    await controller.loadLyrics(_kgSong);
    expect(controller.state.lines, isNotEmpty);
    expect(controller.state.lines.first.plainText, contains('主角'));

    const other = Song(
      id: 'kg_OTHER',
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      duration: 269,
      source: 'kg',
    );
    final future = controller.loadLyrics(other);
    // loadLyrics 的状态更新是同步的，切歌当帧就不应再渲染上一首歌词。
    expect(
      controller.state.lines,
      isEmpty,
      reason: '切歌必须立即清空旧歌词，不能等新歌词加载完成才替换',
    );
    expect(controller.state.isLoading, isTrue);
    expect(controller.state.currentSongId, other.id);
    await future;
    expect(controller.state.lines, isNotEmpty);
    expect(controller.state.lines.first.plainText, contains('晴天'));
  });

  test('内存歌词缓存命中时零网络请求', () async {
    final fake = _FakeManager((song) async {
      return const LyricResult(lrc: '[00:00.00]网络歌词');
    });
    final cache = LyricCacheService();
    final cachedSong = Song(
      id: 'kg_CACHE_HIT_TEST',
      title: '缓存测试',
      artist: 'artist',
      album: 'album',
      duration: 100,
      source: 'kg',
    );
    cache.put(cachedSong, [
      LyricLine(
        startTimeMs: 0,
        endTimeMs: 1000,
        words: [LyricWord(word: '缓存歌词', startTimeMs: 0, endTimeMs: 1000)],
      ),
    ], hasYrc: false);

    final controller = LyricController(fake, TtmlDbService(), cache);
    await controller.loadLyrics(cachedSong);

    expect(fake.calls, 0, reason: '缓存命中不应发起网络请求');
    expect(controller.state.lines.single.plainText, '缓存歌词');
    expect(controller.state.isLoading, isFalse);
  });

  test('在线歌词请求会等待音源插件就绪后才发起', () async {
    final fake = _FakeManager((song) async {
      return LyricResult(lrc: '[00:00.00]${song.title}');
    });
    final readyCompleter = Completer<void>();
    var sourcesReady = false;
    final controller = LyricController(fake, TtmlDbService())
      ..ensureSourcesReady = () async {
        await readyCompleter.future;
        sourcesReady = true;
      };

    final load = controller.loadLyrics(_kgSong);
    // 给微任务一个执行机会，确认请求被插件就绪门控挡住。
    await Future<void>.delayed(Duration.zero);
    expect(sourcesReady, isFalse);
    expect(fake.calls, 0, reason: '插件未就绪前不应发起在线歌词请求');

    readyCompleter.complete();
    await load;
    expect(sourcesReady, isTrue);
    expect(fake.calls, 1);
    expect(controller.state.lines, isNotEmpty);
  });
}
