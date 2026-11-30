import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/core/l10n/app_locale.dart';
import 'package:mintmusic/core/l10n/l10n.dart';
import 'package:mintmusic/features/discover/application/discover_providers.dart';
import 'package:mintmusic/features/discover/data/discover_repository.dart';
import 'package:mintmusic/features/discover/domain/models/leaderboard.dart';
import 'package:mintmusic/features/discover/domain/models/playlist.dart';
import 'package:mintmusic/features/discover/presentation/discover_page.dart';
import 'package:mintmusic/features/plugin/domain/plugin_types.dart';
import 'package:mintmusic/features/settings/application/plugin_providers.dart';
import 'package:mintmusic/features/settings/application/settings_providers.dart';
import 'package:mintmusic/features/settings/domain/models/plugin_info.dart';

/// 发现页推荐歌单"切走页面再回来一直转圈"的回归：
/// notifier 被重建后 state 回到初始 loading，页面侧的一次性首拉标记已置位，
/// 若 notifier 不自行补拉就永久卡在 loading（切平台才恢复）。
class _FakeRepo implements DiscoverRepository {
  _FakeRepo(this._fetch);

  final Future<List<Playlist>> Function() _fetch;
  int calls = 0;

  @override
  Future<List<Playlist>> getCategoryPlaylists({
    required String sortId,
    required String tagId,
    required int page,
    required int limit,
    String sourceId = 'wy',
  }) {
    calls++;
    return _fetch();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _playlist = Playlist(
  id: 'p1',
  title: '推荐歌单',
  description: '',
  songCount: 10,
  source: 'tx',
);

Future<void> _waitUntil(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('等待条件超时');
}

ProviderContainer _container(_FakeRepo repo) {
  return ProviderContainer(
    overrides: [
      discoverRepositoryProvider.overrideWithValue(repo),
      pluginInitializedProvider.overrideWith((ref) async {}),
      discoverSourceIdProvider.overrideWith((ref) => 'tx'),
    ],
  );
}

void main() {
  test('notifier 重建后自动补拉，不会永久卡在 loading', () async {
    final repo = _FakeRepo(() async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return const [_playlist];
    });
    final container = _container(repo);
    addTearDown(container.dispose);
    container.listen(categoryPlaylistsProvider, (_, __) {});

    await _waitUntil(() => container.read(categoryPlaylistsProvider).hasValue);
    expect(repo.calls, 1);

    // 模拟 provider 依赖失效导致的 notifier 重建：state 立即回到 loading
    container.invalidate(categoryPlaylistsProvider);
    expect(container.read(categoryPlaylistsProvider).isLoading, isTrue);

    await _waitUntil(() => container.read(categoryPlaylistsProvider).hasValue);
    expect(repo.calls, 2, reason: '重建后 must 自行补拉，否则页面一直转圈');
    expect(container.read(categoryPlaylistsProvider).value, [_playlist]);
  });

  test('插件初始化状态失效不再连带重建推荐歌单 notifier', () async {
    final repo = _FakeRepo(() async => const [_playlist]);
    final container = _container(repo);
    addTearDown(container.dispose);
    container.listen(categoryPlaylistsProvider, (_, __) {});

    await _waitUntil(() => container.read(categoryPlaylistsProvider).hasValue);
    final notifier = container.read(categoryPlaylistsProvider.notifier);

    container.invalidate(pluginInitializedProvider);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(container.read(categoryPlaylistsProvider.notifier), same(notifier));
    expect(container.read(categoryPlaylistsProvider).hasValue, isTrue);
    expect(repo.calls, 1, reason: '插件初始化 invalidate 不应触发推荐歌单重载');
  });
  _pluginHintTests();
}

class _EmptyPluginsNotifier extends PluginsNotifier {
  @override
  Future<List<PluginInfo>> build() async => const [];
}

class _OnePluginNotifier extends PluginsNotifier {
  @override
  Future<List<PluginInfo>> build() async => [
        PluginInfo(
          id: 'p1',
          name: '测试插件',
          version: '1.0',
          author: 'test',
          installTime: DateTime.now(),
        ),
      ];
}

Future<void> _pumpDiscoverPage(
  WidgetTester tester, {
  required PluginsNotifier plugins,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        defaultSourceIdProvider.overrideWithValue('wy'),
        discoverSupportedSourcesProvider.overrideWithValue(<SourceInfo>[]),
        playlistTagsProvider.overrideWith((ref) async => <PlaylistTagGroup>[]),
        hotPlaylistTagsProvider
            .overrideWith((ref) async => <PlaylistTag>[]),
        leaderboardsProvider.overrideWith((ref) async => <Leaderboard>[]),
        discoverRepositoryProvider
            .overrideWithValue(_FakeRepo(() async => const [])),
        pluginInitializedProvider.overrideWith((ref) async {}),
        pluginsProvider.overrideWith(() => plugins),
      ],
      child: const L10n(
        locale: AppLocale.zhCn,
        child: MaterialApp(home: DiscoverPage()),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void _pluginHintTests() {
  testWidgets('无插件且无数据时发现页提示先添加插件', (tester) async {
    await _pumpDiscoverPage(tester, plugins: _EmptyPluginsNotifier());
    expect(find.text('请先添加插件'), findsOneWidget);
    expect(find.textContaining('洛雪格式插件需要先添加'), findsOneWidget);
    expect(find.text('前往添加插件'), findsOneWidget);
    expect(find.text('暂无歌单数据'), findsNothing);
  });

  testWidgets('已安装插件时仍显示原有空状态', (tester) async {
    await _pumpDiscoverPage(tester, plugins: _OnePluginNotifier());
    expect(find.text('请先添加插件'), findsNothing);
    expect(find.text('暂无歌单数据'), findsOneWidget);
  });
}
