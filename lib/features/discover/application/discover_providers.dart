import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../data/discover_repository.dart';
import '../domain/models/playlist.dart';
import '../domain/models/leaderboard.dart';
import '../../player/domain/models/song.dart';
import '../../plugin/application/plugin_providers.dart';
import '../../plugin/domain/plugin_types.dart';
import '../../settings/application/settings_providers.dart';

final discoverRepositoryProvider = Provider<DiscoverRepository>((ref) {
  final manager = ref.watch(musicSourceManagerProvider);
  return DiscoverRepository(manager);
});

final discoverSourceIdProvider = StateProvider<String>((ref) => ref.read(defaultSourceIdProvider));

final discoverSupportedSourcesProvider = Provider<List<SourceInfo>>((ref) {
  // 必须 watch 初始化完成状态：v2 插件（洛雪兼容环境 / 澜音 v2）的激活与
  // LX Guest 动态上报 provider 都是异步的，否则此 provider 会在初始化完成前
  // 缓存一个空列表，导致发现页识别不到插件平台。
  ref.watch(pluginInitializedProvider);
  ref.watch(v2PluginInitializedProvider);
  final manager = ref.watch(musicSourceManagerProvider);
  return manager.getDiscoverSupportedSources();
});

/// 发现页/搜索页的数据全部来自 v2 插件，插件激活是异步的。
/// FutureProvider 首次执行若早于激活完成，会缓存一份「空数据」结果，
/// 表现为一直 loading、随后显示无数据，下拉刷新才恢复。
/// 这里统一 await 插件初始化完成，CeruMusic 的秒加载也来自同样的顺序保证。
Future<void> _waitPlugins(Ref ref) => ref.watch(pluginInitializedProvider.future);

/// notifier 内部专用：只读取初始化状态，不建立 watch 依赖。
/// 否则插件管理页 invalidate(pluginInitializedProvider) 会连带重建
/// categoryPlaylistsProvider，state 回到 loading 而页面不会再次触发首拉，
/// 表现为推荐歌单一直转圈（切平台才恢复）。
/// 也不直接 await `.future`：invalidate 后旧 future 可能悬挂，同样卡住 loading；
/// 这里轮询当前 AsyncValue，既能感知重新初始化也有上限。
Future<void> _waitPluginsInNotifier(Ref ref) async {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (true) {
    final pluginState = ref.read(pluginInitializedProvider);
    if (pluginState.hasValue) return;
    if (pluginState.hasError) throw pluginState.error ?? StateError('插件初始化失败');
    if (DateTime.now().isAfter(deadline)) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

final hotPlaylistsProvider = FutureProvider<List<Playlist>>((ref) async {
  await _waitPlugins(ref);
  final repo = ref.watch(discoverRepositoryProvider);
  final sourceId = ref.watch(discoverSourceIdProvider);
  return repo.getHotPlaylists(sourceId: sourceId);
});

final hotSearchTagsProvider = FutureProvider<List<String>>((ref) async {
  await _waitPlugins(ref);
  final repo = ref.watch(discoverRepositoryProvider);
  return repo.getHotSearchTags();
});

final searchQueryProvider = StateProvider<String>((ref) => '');

final searchResultsProvider = FutureProvider<List<Song>>((ref) async {
  await _waitPlugins(ref);
  final query = ref.watch(searchQueryProvider);
  if (query.isEmpty) return [];
  final repo = ref.watch(discoverRepositoryProvider);
  return repo.search(query);
});

final playlistDetailProvider = FutureProvider.family<Playlist?, String>((ref, playlistId) async {
  await _waitPlugins(ref);
  final repo = ref.watch(discoverRepositoryProvider);
  return repo.getPlaylistDetail(playlistId);
});

/// 插件账号歌单详情。family key 为 `pluginId|歌单ID`，从「我的歌单」的
/// 插件区块进入时携带 ownerId，保证使用登录账号所在的插件实例取数据。
final pluginPlaylistDetailProvider = FutureProvider.family<Playlist?, String>((ref, key) async {
  await _waitPlugins(ref);
  final separator = key.indexOf('|');
  if (separator <= 0 || separator == key.length - 1) return null;
  final pluginId = key.substring(0, separator);
  final playlistId = key.substring(separator + 1);
  final repo = ref.watch(discoverRepositoryProvider);
  return repo.getPluginPlaylistDetail(playlistId, pluginId: pluginId);
});

final playlistTagsProvider = FutureProvider<List<PlaylistTagGroup>>((ref) async {
  await _waitPlugins(ref);
  final repo = ref.watch(discoverRepositoryProvider);
  final sourceId = ref.watch(discoverSourceIdProvider);
  return repo.getPlaylistTags(sourceId: sourceId);
});

final hotPlaylistTagsProvider = FutureProvider<List<PlaylistTag>>((ref) async {
  await _waitPlugins(ref);
  final repo = ref.watch(discoverRepositoryProvider);
  final sourceId = ref.watch(discoverSourceIdProvider);
  return repo.getHotPlaylistTags(sourceId: sourceId);
});

final activeTagIdProvider = StateProvider<String>((ref) => '');

final activeCategoryNameProvider = StateProvider<String>((ref) => '热门');

final categoryPlaylistsPageProvider = StateProvider<int>((ref) => 1);

final categoryPlaylistsProvider = StateNotifierProvider<CategoryPlaylistsNotifier, AsyncValue<List<Playlist>>>((ref) {
  final repo = ref.watch(discoverRepositoryProvider);
  return CategoryPlaylistsNotifier(repo, ref);
});

class CategoryPlaylistsNotifier extends StateNotifier<AsyncValue<List<Playlist>>> {
  final DiscoverRepository _repo;
  final Ref _ref;

  CategoryPlaylistsNotifier(this._repo, this._ref)
      : super(const AsyncValue.loading()) {
    // notifier 可能因依赖失效被重建，重建后 state 回到 loading，
    // 而发现页只在 State 首次 build 时拉一次数据；若不自行补拉，
    // 推荐歌单会一直转圈（直到用户切平台才恢复）。
    Future.microtask(() {
      try {
        fetchPlaylists(
          sortId: 'hot',
          tagId: _ref.read(activeTagIdProvider),
          sourceId: _ref.read(discoverSourceIdProvider),
          reset: true,
        );
      } catch (_) {
        // 页面/Provider 已销毁时忽略，调用链内部也会写入 error 状态。
      }
    });
  }

  int _page = 1;
  bool _noMore = false;
  bool _loadingMore = false;

  /// 每次「换源/换标签/刷新」都递增；旧请求的返回必须被丢弃，
  /// 否则切到失败平台再切回来时，旧请求会把状态写坏，正常平台也卡在加载。
  int _generation = 0;
  String _key = '';

  bool get noMore => _noMore;
  bool get loadingMore => _loadingMore;

  Future<void> fetchPlaylists({
    required String sortId,
    required String tagId,
    String? sourceId,
    bool reset = false,
  }) async {
    final src = sourceId ?? 'wy';
    final key = '$src|$sortId|$tagId';

    // 换源/换标签必然是一次全新的加载，不能沿用旧请求的分页状态，
    // 也不能被 _loadingMore 挡掉（这是切换平台后卡死的根因）。
    if (reset || key != _key) {
      _generation++;
      _key = key;
      _page = 1;
      _noMore = false;
      _loadingMore = false;
      state = const AsyncValue.loading();
    }
    if (_loadingMore) return;

    final generation = _generation;
    _loadingMore = true;
    try {
      // 首次进入发现页时插件可能还在激活，等待完成再取数据，
      // 否则会缓存空列表，出现「一直加载→无数据→刷新才恢复」。
      await _waitPluginsInNotifier(_ref);
      if (generation != _generation) return;

      final playlists = await _repo.getCategoryPlaylists(
        sortId: sortId,
        tagId: tagId,
        page: _page,
        limit: 30,
        sourceId: src,
      );
      if (generation != _generation) return;

      state = reset || _page == 1
          ? AsyncValue.data(playlists)
          : AsyncValue.data([...state.valueOrNull ?? [], ...playlists]);

      if (playlists.length < 30) {
        _noMore = true;
      } else {
        _page++;
      }
    } catch (e, st) {
      if (generation == _generation) {
        state = AsyncValue.error(e, st);
      }
    } finally {
      if (generation == _generation) _loadingMore = false;
    }
  }
}

final leaderboardsProvider = FutureProvider<List<Leaderboard>>((ref) async {
  await _waitPlugins(ref);
  final repo = ref.watch(discoverRepositoryProvider);
  final sourceId = ref.watch(discoverSourceIdProvider);
  return repo.getLeaderboards(sourceId: sourceId);
});

enum DiscoverTab { playlists, leaderboards }

final discoverTabProvider = StateProvider<DiscoverTab>((ref) => DiscoverTab.playlists);