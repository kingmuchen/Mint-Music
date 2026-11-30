import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../domain/plugin_types.dart';
import '../data/plugin_service.dart';
import 'music_source_manager.dart';
import 'plugin_test_service.dart';
import 'v2/v2_plugin_service.dart';
import 'v3/v3_plugin_service.dart';

// 内置 Dart 音源已移除：neteaseMusicSourceProvider / kugouMusicSourceProvider /
// musicSourceProvider(MusicSourceProvider) 全部删除。歌词/封面/搜索统一走
// MusicSourceManager（v2 插件优先，其次旧版 LX 插件）。
final pluginServiceProvider = Provider<PluginService>((ref) {
  final service = PluginService();
  ref.onDispose(() => service.dispose());
  return service;
});

/// v2 插件系统（新版 CeruMusic 插件方案）的编排服务。
/// 由 PluginService 持有，保证安装/初始化/卸载走同一个实例。
final v2PluginServiceProvider = Provider<V2PluginService>((ref) {
  return ref.watch(pluginServiceProvider).v2;
});

/// v3 插件系统（CeruMusic v3 契约的 Flutter 子集）。
/// 与 v2 并行存在，由 [pluginInitializedProvider] 统一驱动初始化。
final v3PluginServiceProvider = Provider<V3PluginService>((ref) {
  return ref.watch(pluginServiceProvider).v3;
});

/// v2 平台实现/能力实现选择变更计数。
/// 选择只保存在 V2PluginService 内部，UI 需要显式 watching 才能即时刷新。
final v2RoutingRevisionProvider = StateProvider<int>((ref) => 0);

/// v2 插件初始化。与旧版 pluginInitializedProvider 并行，
/// 两者都完成后 MusicSourceManager 才能看到完整音源列表。
final v2PluginInitializedProvider = FutureProvider<void>((ref) async {
  final service = ref.watch(v2PluginServiceProvider);
  print('[PluginProviders] 开始初始化 v2 插件系统...');
  await service.initialize();
  print('[PluginProviders] v2 插件系统初始化完成，'
      '已激活 ${service.hosts.length} 个插件');
});

final pluginInitializedProvider = FutureProvider<void>((ref) async {
  // 等 v2 插件系统就绪，确保洛雪兼容环境等 Provider 出现在音源列表里。
  await ref.watch(v2PluginInitializedProvider.future);
  final pluginService = ref.watch(pluginServiceProvider);
  print('[PluginProviders] 开始初始化插件系统...');
  await pluginService.initializePlugins();
  print('[PluginProviders] 插件系统初始化完成');
  print('[PluginProviders] 已加载插件数量: ${pluginService.enabledPlugins.length}');
  for (final plugin in pluginService.enabledPlugins) {
    print('[PluginProviders] - 插件: ${plugin.pluginInfo?.name ?? "未知"}');
    print('[PluginProviders]   源数量: ${plugin.sources.length}');
    for (final source in plugin.sources) {
      print('[PluginProviders]     - ${source.name}');
    }
    print('[PluginProviders]   源操作:');
    for (final entry in plugin.sourceActions.entries) {
      print('[PluginProviders]     - ${entry.key}: ${entry.value}');
    }
  }
});

final musicSourceManagerProvider = Provider<MusicSourceManager>((ref) {
  final pluginService = ref.watch(pluginServiceProvider);
  final manager = MusicSourceManager(pluginService);
  ref.onDispose(() => manager.dispose());
  return manager;
});

final pluginTestServiceProvider = Provider<PluginTestService>((ref) {
  return PluginTestService(
    manager: ref.watch(musicSourceManagerProvider),
    pluginService: ref.watch(pluginServiceProvider),
  );
});

final pluginSupportedSourcesProvider = Provider<List<SourceInfo>>((ref) {
  ref.watch(pluginInitializedProvider);

  final manager = ref.watch(musicSourceManagerProvider);
  final sources = manager.getPluginSupportedSources();
  print('[PluginProviders] 获取插件支持的源数量: ${sources.length}');
  for (final source in sources) {
    print('[PluginProviders]   - ${source.id}: ${source.name}');
  }
  return sources;
});

/// 「我的歌单」页的插件区块：`contributes.playlistSections` 聚合结果。
final v2PlaylistSectionsProvider = Provider<List<V2PlaylistSectionEntry>>((ref) {
  ref.watch(pluginInitializedProvider);
  return ref.read(v2PluginServiceProvider).getPlaylistSections();
});

/// 单个插件区块的 NativeView（歌单卡片、未登录提示、登录/刷新按钮）。
/// key 为 `pluginId|surfaceId`，登录态变化后由 UI 显式 invalidate。
final v2PlaylistSectionViewProvider =
    FutureProvider.family<Map<String, dynamic>, String>((ref, key) async {
  await ref.watch(pluginInitializedProvider.future);
  final sections = ref.watch(v2PlaylistSectionsProvider);
  final section = sections.where((e) => e.key == key).firstOrNull;
  if (section == null) throw StateError('插件歌单区块已不可用: $key');
  return ref.read(v2PluginServiceProvider).renderPlaylistSection(section);
});

final searchSupportedSourcesProvider = Provider<List<SourceInfo>>((ref) {
  ref.watch(pluginInitializedProvider);

  final manager = ref.watch(musicSourceManagerProvider);
  final sources = manager.getSearchSupportedSources();
  print('[PluginProviders] 获取支持搜索的源数量: ${sources.length}');
  for (final source in sources) {
    print('[PluginProviders]   - ${source.id}: ${source.name}');
  }
  return sources;
});
