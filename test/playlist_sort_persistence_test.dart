import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/library/data/playlist_sort_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final store = PlaylistSortStore();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('未保存过时返回 null，页面按默认排序展示', () async {
    expect(await store.load('p1'), isNull);
  });

  test('保存的排序方式与方向可以原样读回', () async {
    await store.save(
      'p1',
      const PlaylistSortPreference(mode: 'title', ascending: false),
    );
    expect(
      await store.load('p1'),
      const PlaylistSortPreference(mode: 'title', ascending: false),
    );
  });

  test('每个歌单各自保存，互不影响', () async {
    await store.save(
      'p1',
      const PlaylistSortPreference(mode: 'title', ascending: false),
    );
    await store.save(
      'p2',
      const PlaylistSortPreference(mode: 'artist', ascending: true),
    );
    expect((await store.load('p1'))?.mode, 'title');
    expect((await store.load('p1'))?.ascending, isFalse);
    expect((await store.load('p2'))?.mode, 'artist');
    expect((await store.load('p2'))?.ascending, isTrue);
    expect(await store.load('p3'), isNull);
  });

  test('重复保存以最后一次为准', () async {
    await store.save(
      'p1',
      const PlaylistSortPreference(mode: 'title', ascending: true),
    );
    await store.save(
      'p1',
      const PlaylistSortPreference(mode: 'custom', ascending: true),
    );
    expect((await store.load('p1'))?.mode, 'custom');
  });

  test('损坏的存储值不会抛异常', () async {
    SharedPreferences.setMockInitialValues({'playlist_sort_v1:p1': ''});
    expect(await store.load('p1'), isNull);

    SharedPreferences.setMockInitialValues({'playlist_sort_v1:p1': ':desc'});
    expect(await store.load('p1'), isNull);

    SharedPreferences.setMockInitialValues({'playlist_sort_v1:p1': 'artist'});
    expect(
      await store.load('p1'),
      const PlaylistSortPreference(mode: 'artist', ascending: true),
    );
  });
}
