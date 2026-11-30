import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../data/plugin_repository.dart';
import '../domain/models/plugin_info.dart';
import '../../plugin/application/plugin_providers.dart';

export '../../plugin/application/plugin_providers.dart'
    show
        musicSourceManagerProvider,
        pluginSupportedSourcesProvider,
        pluginServiceProvider,
        pluginInitializedProvider,
        v2PluginServiceProvider,
        v2PluginInitializedProvider,
        v2RoutingRevisionProvider,
        v3PluginServiceProvider;

final pluginRepositoryProvider = Provider<PluginRepository>((ref) {
  return PluginRepository();
});

final pluginsProvider =
    AsyncNotifierProvider<PluginsNotifier, List<PluginInfo>>(
      PluginsNotifier.new,
    );

/// Holds the results of the latest plugin update check.
final pluginUpdateResultsProvider =
    StateProvider<List<PluginUpdateResult>>((ref) => []);

/// Holds plugin-initiated update notices (from `lx.send('updateAlert', ...)`).
/// Each entry contains: pluginName, pluginVersion, pluginId, data (with log and updateUrl).
final pluginScriptUpdateNoticesProvider =
    StateProvider<List<Map<String, dynamic>>>((ref) => []);

class PluginsNotifier extends AsyncNotifier<List<PluginInfo>> {
  @override
  Future<List<PluginInfo>> build() async {
    final repo = ref.read(pluginRepositoryProvider);
    final v1 = await repo.loadPlugins();
    // v2/v3 插件各自使用独立存储键，必须合并进列表，
    // 否则安装成功后插件管理页仍然显示「暂无插件」。
    final v2 = await ref.read(v2PluginServiceProvider).loadPlugins();
    final v3 = await ref.read(v3PluginServiceProvider).loadPlugins();
    return [...v1, ...v2, ...v3];
  }

  Future<PluginInfo> selectAndAddPlugin(String type) async {
    final pluginService = ref.read(pluginServiceProvider);
    final plugin = await pluginService.selectAndAddPlugin(type);
    ref.invalidate(pluginInitializedProvider);
    ref.invalidateSelf();
    return plugin;
  }

  Future<PluginInfo> downloadAndAddPlugin(String url, String type) async {
    final pluginService = ref.read(pluginServiceProvider);
    final plugin = await pluginService.downloadAndAddPlugin(url, type);
    ref.invalidate(pluginInitializedProvider);
    ref.invalidateSelf();
    return plugin;
  }

  Future<void> uninstallPlugin(String id) async {
    final pluginService = ref.read(pluginServiceProvider);
    await pluginService.uninstallPlugin(id);
    ref.invalidate(pluginInitializedProvider);
    ref.invalidateSelf();
  }

  Future<void> togglePlugin(String id, bool isEnabled) async {
    final previousPlugins = state.asData?.value;
    if (previousPlugins != null) {
      // Update the settings page before the plugin engine is initialized.
      // The actual runtime switch and persistence continue below.
      final optimisticPlugins = previousPlugins.map((plugin) {
        final nextIsEnabled = isEnabled
            ? plugin.id == id
            : plugin.id == id
            ? false
            : plugin.isEnabled;
        return plugin.copyWith(isEnabled: nextIsEnabled);
      }).toList();
      state = AsyncData(optimisticPlugins);
    }

    final pluginService = ref.read(pluginServiceProvider);
    try {
      await pluginService.togglePlugin(id, isEnabled);
      ref.invalidate(pluginInitializedProvider);
      final refreshedPlugins = await ref
          .read(pluginRepositoryProvider)
          .loadPlugins();
      state = AsyncData(refreshedPlugins);
    } catch (error, stackTrace) {
      if (previousPlugins != null) {
        state = AsyncData(previousPlugins);
      } else {
        state = AsyncError(error, stackTrace);
      }
      rethrow;
    }
  }

  /// Check all installed plugins for updates.
  ///
  /// 设置页传入合并后的 v1/v2/v3 插件列表；启动时沿用仓库内的 v1 列表。
  Future<void> checkForUpdates([List<PluginInfo>? plugins]) async {
    final repo = ref.read(pluginRepositoryProvider);
    final results = await repo.checkAllPluginUpdates(plugins);
    ref.read(pluginUpdateResultsProvider.notifier).state = results;
  }
}
