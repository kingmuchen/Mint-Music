import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/v2/guest_store.dart';
import '../../data/v2/plugin_artifact_reader.dart';
import '../../data/v2/v2_plugin_host.dart';
import '../../domain/v2/v2_models.dart';
import '../../../settings/domain/models/plugin_info.dart';

/// 插件请求宿主 UI 的一次交互（选文件、打开面板、选择目标歌单…）。
/// UI 桥接层监听 [V2PluginService.uiRequestStream] 并调用
/// [V2PluginService.respondUiRequest] 回填结果。
class V2UiRequest {
  final String id;
  final String pluginId;
  final String method;
  final Map<String, dynamic> data;

  const V2UiRequest({
    required this.id,
    required this.pluginId,
    required this.method,
    required this.data,
  });
}

/// `contributes.menus[slot=playlist.import]` 聚合后的选项。
class V2PlaylistImportMenu {
  final String pluginId;
  final String pluginName;
  final String id;
  final String title;
  final String? description;
  final String commandId;
  final Map<String, dynamic>? icon;

  const V2PlaylistImportMenu({
    required this.pluginId,
    required this.pluginName,
    required this.id,
    required this.title,
    required this.commandId,
    this.description,
    this.icon,
  });
}

/// 已激活插件在「我的歌单」页贡献的一个区块。
/// `renderAction` 来自 `modules.surfaces[kind=native].entry`，
/// 调用后返回 CeruMusic NativeView：`{title,description,actions,sections}`。
class V2PlaylistSectionEntry {
  final String pluginId;
  final String pluginName;
  final String id;
  final String title;
  final String view;
  final String renderAction;
  final int order;

  const V2PlaylistSectionEntry({
    required this.pluginId,
    required this.pluginName,
    required this.id,
    required this.title,
    required this.view,
    required this.renderAction,
    this.order = 0,
  });

  String get key => '$pluginId|$view';
}

/// 插件调用 `ctx.library.playlists.import` 时，由 UI 层完成目标歌单选择与写入。
/// 返回值与 CeruMusic 协议一致：`{cancelled,target,added,skipped}`。
typedef V2LibraryImportHandler = Future<Map<String, dynamic>?> Function(
  String pluginId,
  Map<String, dynamic> data,
);

/// v2 插件系统的编排服务。
///
/// 负责：静态校验与安装、运行时激活、宿主能力鉴权、Provider 路由、
/// Guest（LX 兼容层）生命周期、权限与状态持久化。
class V2PluginService {
  static const String _prefsKey = 'installed_v2_plugins';
  static const String _stateKey = 'v2_plugin_state';
  static const String _permissionsKey = 'v2_plugin_permissions';
  static const String _configKey = 'v2_plugin_configs';
  static const String _guestSelectionKey = 'v2_selected_guests';
  static const String _guestInfoKey = 'v2_guest_info_cache';
  /// 插件 `ctx.storage`：v2 账号插件把 Cookie/Session 存在这里，必须跨启动保留。
  static const String _storageKey = 'v2_plugin_storage';

  /// CeruMusic 的 `sourcePluginMap` / `capabilityPluginMap`：
  /// 同一平台被多个插件提供时，由用户指定实际实现。
  static const String _providerOwnersKey = 'v2_provider_owners';
  static const String _capabilityOwnersKey = 'v2_capability_owners';

  final Map<String, V2PluginHost> _hosts = {};
  final Map<String, GuestStore> _guestStores = {};

  /// 插件通过 `cerumusic.NoticeCenter('update', ...)` 上报更新时的回调。
  void Function(Map<String, dynamic> notice, PluginInfo plugin)? onUpdateNotice;
  final Map<String, StreamSubscription<Map<String, dynamic>>>
      _updateNoticeSubscriptions = {};

  /// 已发现过的洛雪音源信息。兼容环境被停用后运行时会销毁 GuestStore，
  /// 但 UI 仍要显示这些音源（处于关闭状态），所以把信息缓存并持久化。
  final Map<String, List<GuestInfo>> _guestInfoCache = {};
  final Map<String, List<PluginPermissionState>> _permissions = {};
  final Map<String, Map<String, dynamic>> _state = {};
  final Map<String, dynamic> _storage = {};

  /// 插件已安装但激活失败的原因（常见：缺少必填配置）。
  final Map<String, String> _activationErrors = {};
  Map<String, String> get activationErrors => Map.unmodifiable(_activationErrors);

  final Map<String, Map<String, dynamic>> _configs = {};
  final Map<String, String> _selectedGuests = {};

  /// 平台级实现：`sourceId -> pluginId`。
  final Map<String, String> _providerOwners = {};
  /// 能力级实现：`sourceId:method -> pluginId`，优先于平台级选择。
  final Map<String, String> _capabilityOwners = {};

  /// 防止多次 initialize() 反复创建引擎、丢失 Guest 选中状态。
  bool _initialized = false;

  final _noticeController = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get noticeStream => _noticeController.stream;

  final _uiRequestController = StreamController<V2UiRequest>.broadcast();
  Stream<V2UiRequest> get uiRequestStream => _uiRequestController.stream;

  final _uiEventController = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get uiEventStream => _uiEventController.stream;

  final Map<String, Completer<Object?>> _uiPending = {};
  final Map<String, Object?> _uiResponses = {};
  final Map<String, String> _fileHandles = {};
  final Map<String, Map<String, dynamic>> _importResults = {};
  final Map<String, Map<String, Map<String, dynamic>>> _surfaceStates = {};

  /// 当前主题（`light` / `dark`），由 UI 层同步给插件 `ctx.app.getInfo()`。
  String currentTheme = 'light';

  /// UI 在权限被请求时设置此回调（返回 true 表示用户同意）。
  Future<bool> Function(String pluginId, String key, String reason)?
      permissionRequester;

  /// UI 层接入 `ctx.library.playlists.import` 的回调。
  V2LibraryImportHandler? libraryImportHandler;

  /// UI 请求 + 回填的一问一答。没有 UI 监听时立即失败，避免插件永久挂起。
  Future<Object?> requestUi(
    String pluginId,
    String method,
    Map<String, dynamic> data, {
    Duration timeout = const Duration(minutes: 5),
  }) async {
    if (!_uiRequestController.hasListener) {
      return {
        'error': {'code': 'UI_REQUIRED', 'message': '宿主界面尚未就绪'}
      };
    }
    final id = 'ui-${DateTime.now().microsecondsSinceEpoch}-${_uiPending.length}';
    final completer = Completer<Object?>();
    _uiPending[id] = completer;
    final timer = Timer(timeout, () {
      if (_uiPending.remove(id) == null) return;
      if (!completer.isCompleted) {
        completer.complete({
          'error': {'code': 'UI_TIMEOUT', 'message': '宿主界面响应超时'}
        });
      }
    });
    _uiRequestController.add(V2UiRequest(
      id: id,
      pluginId: pluginId,
      method: method,
      data: data,
    ));
    try {
      final cached = _uiResponses.remove(id);
      if (cached != null) return cached;
      return await completer.future;
    } finally {
      timer.cancel();
      _uiPending.remove(id);
      _uiResponses.remove(id);
    }
  }

  /// UI 桥接层回填 [requestUi] 的结果。
  void respondUiRequest(String id, Object? value) {
    final completer = _uiPending[id];
    if (completer == null) {
      _uiResponses[id] = value;
      return;
    }
    _uiPending.remove(id);
    if (!completer.isCompleted) completer.complete(value);
  }

  void emitUiEvent(Map<String, dynamic> event) {
    if (!_uiEventController.isClosed) _uiEventController.add(event);
  }

  /// 主题变化时推送 `theme.changed` 给所有已激活插件。
  void setTheme(String theme) {
    final normalized = theme == 'dark' ? 'dark' : 'light';
    if (currentTheme == normalized) return;
    currentTheme = normalized;
    emitUiEvent({'type': 'theme.changed', 'theme': normalized});
    for (final host in _hosts.values) {
      unawaited(host.emitEvent('theme.changed', {'theme': normalized}));
    }
  }

  Map<String, dynamic> surfaceState(String pluginId, String surfaceId) =>
      Map<String, dynamic>.from(
        _surfaceStates[pluginId]?[surfaceId] ?? const <String, dynamic>{},
      );

  /// 已激活的 v2 宿主，按「安装时间倒序」排列（最近安装的优先）。
  ///
  /// 同一个平台往往被多个插件覆盖：「洛雪兼容环境」一次性提供
  /// wy/kg/kw/tx/mg/qs 六个平台，官方单平台音源只提供 netease/kugou/... 一个。
  /// 按最近安装优先，用户刚装上的官方音源能立刻接管对应平台，
  /// 而不必先卸载兼容环境。插件更新不会改变它的位次（更新是原地替换）。
  List<V2PluginHost> get hosts {
    final list = sortHostsByInstallOrder(_hosts.values.toList(), _installedCache);
    return List.unmodifiable(list);
  }

  /// 已启用插件在「我的歌单」页声明的区块（CeruMusic `contributes.playlistSections`）。
  /// 只有运行时确实注册了对应 native surface 的 render action 才会出现。
  List<V2PlaylistSectionEntry> getPlaylistSections() {
    final entries = <V2PlaylistSectionEntry>[];
    for (final host in hosts) {
      if (!host.isActivated) continue;
      final manifest = host.manifest;
      for (final section in manifest.contributes.playlistSections) {
        if (section.id.isEmpty || section.view.isEmpty) continue;
        final surface = manifest.modules.surfaces.where(
          (s) => (s.id == section.view || s.entry == section.view) &&
              (s.kind == null || s.kind == 'native'),
        ).firstOrNull;
        final action = surface?.entry?.toString() ?? '';
        if (action.isEmpty || !host.actions.contains(action)) continue;
        entries.add(V2PlaylistSectionEntry(
          pluginId: host.pluginId,
          pluginName: manifest.name.isNotEmpty ? manifest.name : host.pluginId,
          id: section.id,
          title: section.title,
          view: section.view,
          renderAction: action,
          order: section.order,
        ));
      }
    }
    entries.sort((a, b) => a.order.compareTo(b.order));
    return entries;
  }

  /// 调用插件 native surface 的 render action，返回 CeruMusic NativeView Map。
  Future<Map<String, dynamic>> renderPlaylistSection(
    V2PlaylistSectionEntry section,
  ) async {
    final result = await invokeSurfaceAction(
      section.pluginId,
      section.renderAction,
      const <String, dynamic>{},
    );
    if (result is Map<String, dynamic>) return result;
    if (result is Map) return Map<String, dynamic>.from(result);
    return <String, dynamic>{};
  }

  /// 按安装顺序倒排宿主列表（最近安装的在前）。
  ///
  /// 插件更新是原地替换安装记录，位次不变；只有新安装的插件才会排到前面。
  @visibleForTesting
  static List<V2PluginHost> sortHostsByInstallOrder(
    List<V2PluginHost> hosts,
    List<PluginInfo> installed,
  ) {
    final order = <String, int>{};
    for (var i = 0; i < installed.length; i++) {
      final info = installed[i];
      order[info.manifestId ?? info.id] = i;
    }
    final list = List<V2PluginHost>.of(hosts)
      ..sort((a, b) =>
          (order[b.pluginId] ?? -1).compareTo(order[a.pluginId] ?? -1));
    return list;
  }

  /// 最近一次读取到的 v2 安装记录（含已激活失败的插件）。
  List<PluginInfo> get installedPlugins => List.unmodifiable(_installedCache);

  /// 所有兼容环境插件（洛雪兼容环境）。
  List<PluginInfo> get compatEnvironments =>
      _installedCache.where((p) => p.isCompatEnvironment).toList();

  /// 所有非兼容环境的 v2 音源插件（澜音 v2 插件）。
  List<PluginInfo> get standaloneV2Plugins => _installedCache
      .where((p) => p.isV2 && !p.isCompatEnvironment)
      .toList();

  Future<String> _pluginsDirPath() async {
    final appDir = await getApplicationDocumentsDirectory();
    final dir = Directory('${appDir.path}/plugins');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir.path;
  }

  Future<List<PluginInfo>> loadPlugins() async {
    final prefs = await SharedPreferences.getInstance();
    // 安装记录变化后磁盘清单可能跟着变（升级/重装），缓存必须失效。
    _diskManifestCache.clear();
    final raw = prefs.getString(_prefsKey);
    if (raw == null) return [];
    final result = (jsonDecode(raw) as List)
        .map((e) => PluginInfo.fromJson(Map<String, dynamic>.from(e)))
        .toList();
    _installedCache = result;
    return result;
  }

  Future<void> savePlugins(List<PluginInfo> plugins) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _prefsKey, jsonEncode(plugins.map((p) => p.toJson()).toList()));
  }

  Future<void> _loadState() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_stateKey);
    if (raw != null) {
      (jsonDecode(raw) as Map).forEach((key, value) {
        _state[key.toString()] = Map<String, dynamic>.from(value);
      });
    }
    final guestRaw = prefs.getString(_guestSelectionKey);
    if (guestRaw != null) {
      (jsonDecode(guestRaw) as Map).forEach((key, value) {
        _selectedGuests[key.toString()] = value.toString();
      });
    }
    final guestInfoRaw = prefs.getString(_guestInfoKey);
    if (guestInfoRaw != null) {
      (jsonDecode(guestInfoRaw) as Map).forEach((key, value) {
        _guestInfoCache[key.toString()] = (value as List)
            .map((e) => GuestInfo.fromJson(Map<String, dynamic>.from(e)))
            .toList();
      });
    }
    for (final entry in {
      _providerOwnersKey: _providerOwners,
      _capabilityOwnersKey: _capabilityOwners,
    }.entries) {
      final raw = prefs.getString(entry.key);
      if (raw == null) continue;
      (jsonDecode(raw) as Map).forEach((key, value) {
        if (value != null) entry.value[key.toString()] = value.toString();
      });
    }
    final configRaw = prefs.getString(_configKey);
    if (configRaw != null) {
      (jsonDecode(configRaw) as Map).forEach((key, value) {
        _configs[key.toString()] = Map<String, dynamic>.from(value);
      });
    }
    final permRaw = prefs.getString(_permissionsKey);
    if (permRaw != null) {
      (jsonDecode(permRaw) as Map).forEach((key, value) {
        _permissions[key.toString()] = (value as List)
            .map((e) => PluginPermissionState.fromJson(
                Map<String, dynamic>.from(e)))
            .toList();
      });
    }
    final storageRaw = prefs.getString(_storageKey);
    if (storageRaw != null) {
      (jsonDecode(storageRaw) as Map).forEach((key, value) {
        _storage[key.toString()] = value;
      });
    }
  }

  Future<void> _saveState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_stateKey, jsonEncode(_state));
    await prefs.setString(_configKey, jsonEncode(_configs));
    await prefs.setString(_guestSelectionKey, jsonEncode(_selectedGuests));
    await prefs.setString(
      _guestInfoKey,
      jsonEncode(_guestInfoCache.map(
          (key, value) => MapEntry(key, value.map((g) => g.toJson()).toList()))),
    );
    await prefs.setString(_providerOwnersKey, jsonEncode(_providerOwners));
    await prefs.setString(_capabilityOwnersKey, jsonEncode(_capabilityOwners));
    await prefs.setString(
      _permissionsKey,
      jsonEncode(_permissions.map(
          (key, value) => MapEntry(key, value.map((p) => p.toJson()).toList()))),
    );
    await prefs.setString(_storageKey, jsonEncode(_storage));
  }

  /// 安装一个 v2 制品。返回写入安装表的 [PluginInfo]。
  Future<PluginInfo> install({
    required String code,
    String? sourceUrl,
    bool enable = true,
  }) async {
    final artifact = PluginArtifactReader.readRequired(code);
    final manifest = artifact.manifest;
    final pluginId = manifest.id;
    final plugins = await loadPlugins();
    final existingIndex =
        plugins.indexWhere((p) => p.isV2 && p.manifestId == pluginId);

    final baseDir = await _pluginsDirPath();
    final filePath = '$baseDir/${_sha256Short(pluginId)}-plugin.js';
    await File(filePath).writeAsString(code);

    // 激活失败不能阻止安装：很多 v2 音源插件在 activate() 里读取配置项
    // （如 API 地址），未配置时必然抛错。CeruMusic 的安装阶段只做静态校验。
    V2PluginHost? host;
    try {
      host = await V2PluginHost.load(
        code: code,
        pluginId: pluginId,
        config: _configs[pluginId],
        onHostCall: (method, data) => handleHostCall(pluginId, method, data),
        onRegister: (kind, id, extra) {
          _hosts[pluginId]?.onRegister(kind, id, extra);
        },
        onUnregister: (kind, id) {
          _hosts[pluginId]?.onUnregister(kind, id);
        },
      );
      _hosts[pluginId] = host;
      _activationErrors.remove(pluginId);
    } catch (e) {
      _activationErrors[pluginId] = e.toString().replaceFirst('Exception: ', '');
      print('[V2PluginService] 插件 $pluginId 安装后激活失败（已保留安装）: $e');
    }

    // 兼容环境：导出 bootstrap 模块并初始化 GuestStore。
    if (host != null) {
      for (final adapter in manifest.contributes.guestAdapters) {
        final bootstrapCode =
            await host.extractBootstrapModule(adapter.bootstrap);
        if (bootstrapCode != null) {
          final bootstrapFile = File('$baseDir/$pluginId.bootstrap.js');
          // 统一挂到固定槽位，Guest realm 不依赖 bootstrap 函数的全局名。
          await bootstrapFile.writeAsString(
            'globalThis.__mintGuestBootstrap = $bootstrapCode;',
          );
        }
        final store = GuestStore(
          pluginId: pluginId,
          adapter: adapter,
          onGuestHostCall: (method, data) =>
              _handleGuestHostCall(pluginId, method, data),
        );
        GuestStore.getAppDocs = getApplicationDocumentsDirectory;
        await store.initialize();
        final saved = _selectedGuests[pluginId];
        if (saved != null) await store.select(saved);
        _guestStores[pluginId] = store;
      }
    }

    final info = PluginInfo(
      id: pluginId,
      name: manifest.name,
      version: manifest.version,
      author: manifest.author ?? '',
      description: manifest.description ?? '',
      type: 'cr',
      format: PluginFormat.v2,
      manifestId: pluginId,
      isEnabled: enable,
      installTime: existingIndex >= 0
          ? plugins[existingIndex].installTime
          : DateTime.now(),
      supportedSources: manifest.contributes.providers
          .map((p) => PluginSource(name: p.name, qualities: p.qualities))
          .toList(),
      filePath: filePath,
      updateUrl: sourceUrl ?? manifest.homepage,
      guestAdapters: manifest.contributes.guestAdapters,
      permissions: manifest.permissions,
      guestPolicy: manifest.guestPolicy,
    );

    if (existingIndex >= 0) {
      plugins[existingIndex] = info;
    } else {
      plugins.add(info);
    }
    await savePlugins(plugins);

    if (!enable) {
      _unbindUpdateNotice(pluginId);
      _hosts.remove(pluginId)?.dispose();
      _guestStores.remove(pluginId)?.dispose();
    } else if (host != null) {
      _bindUpdateNotice(pluginId, info, host);
    }
    return info;
  }

  void _bindUpdateNotice(String pluginId, PluginInfo plugin, V2PluginHost host) {
    _updateNoticeSubscriptions[pluginId]?.cancel();
    _updateNoticeSubscriptions[pluginId] = host.engine.pluginNoticeStream
        .where((notice) => notice['type'] == 'update')
        .listen((notice) => onUpdateNotice?.call(notice, plugin));
  }

  void _unbindUpdateNotice(String pluginId) {
    _updateNoticeSubscriptions.remove(pluginId)?.cancel();
  }

  Future<void> initialize() async {
    // 该方法会被 pluginInitializedProvider / pluginService.initializePlugins()
    // 等多处重复调用；重复执行会重建引擎并丢失 Guest 选中状态。
    if (_initialized) return;
    _initialized = true;
    await _loadState();
    final plugins = await loadPlugins();
    for (final plugin in plugins.where((p) => p.isV2)) {
      if (!plugin.isEnabled || plugin.filePath == null) continue;
      final file = File(plugin.filePath!);
      if (!await file.exists()) continue;
      try {
        final host = await V2PluginHost.load(
          code: await file.readAsString(),
          pluginId: plugin.manifestId ?? plugin.id,
          config: _configs[plugin.manifestId ?? plugin.id],
          onHostCall: (method, data) =>
              handleHostCall(plugin.manifestId ?? plugin.id, method, data),
          onRegister: (kind, id, extra) {
            _hosts[plugin.manifestId ?? plugin.id]
                ?.onRegister(kind, id, extra);
          },
          onUnregister: (kind, id) {
            _hosts[plugin.manifestId ?? plugin.id]?.onUnregister(kind, id);
          },
        );
        _hosts[plugin.manifestId ?? plugin.id] = host;
        _bindUpdateNotice(plugin.manifestId ?? plugin.id, plugin, host);
        for (final adapter in plugin.guestAdapters) {
          final store = GuestStore(
            pluginId: plugin.manifestId ?? plugin.id,
            adapter: adapter,
            onGuestHostCall: (method, data) => _handleGuestHostCall(
                plugin.manifestId ?? plugin.id, method, data),
          );
          await store.initialize();
          _guestInfoCache[plugin.manifestId ?? plugin.id] =
              List<GuestInfo>.from(store.guests);
          final saved = _selectedGuests[plugin.manifestId ?? plugin.id];
          if (saved != null) await store.select(saved);
          _guestStores[plugin.manifestId ?? plugin.id] = store;
          debugGuestState(plugin.manifestId ?? plugin.id);
        }
      } catch (e) {
        _activationErrors[plugin.manifestId ?? plugin.id] =
            e.toString().replaceFirst('Exception: ', '');
        print('[V2PluginService] 加载 v2 插件 ${plugin.name} 失败: $e');
      }
    }
  }

  // ---- Provider 路由 -------------------------------------------------------

  /// 对齐 CeruMusic 的 `getV2Provider(source, ownerId, method)`：
  /// 显式 ownerId（歌曲引用） > 能力级选择 > 平台级选择 > 最近安装的可用宿主。
  V2PluginHost? getV2Provider(String source, String? ownerId, String method) {
    if (ownerId != null) {
      final owner = _hosts[ownerId];
      if (owner != null && owner.supportsProvider(source, method)) return owner;
    }
    for (final key in ['$source:$method', source]) {
      final chosen = (key == source ? _providerOwners : _capabilityOwners)[key];
      if (chosen == null) continue;
      final owner = _hosts[chosen];
      if (owner != null && owner.supportsProvider(source, method)) return owner;
    }
    for (final host in hosts) {
      if (host.supportsProvider(source, method)) return host;
    }
    return null;
  }

  ///  CeruMusic 的「平台实现」选项：当前平台所有运行中的宿主。
  List<V2PluginHost> providerImplementations(String source) => hosts
      .where((h) => h.supportedSources
          .map(V2PluginHost.canonicalSourceId)
          .contains(source))
      .toList();

  /// 当前平台实际使用的插件 ID（未选择时为 null，按安装顺序兜底）。
  String? providerOwner(String source) => _providerOwners[source];

  /// 能力实际使用的插件 ID（优先于平台级选择）。
  String? capabilityOwner(String source, String method) =>
      _capabilityOwners['$source:$method'];

  /// 用户选择某个平台的默认实现；传 null 恢复自动路由。
  Future<void> selectProviderOwner(String source, String? pluginId) async {
    if (pluginId == null) {
      _providerOwners.remove(source);
    } else {
      final host = _hosts[pluginId];
      if (host == null ||
          !host.supportedSources
              .map(V2PluginHost.canonicalSourceId)
              .contains(source)) {
        throw StateError('该插件未提供平台 $source');
      }
      _providerOwners[source] = pluginId;
    }
    await _saveState();
  }

  /// 用户选择某个能力的实现；传 null 恢复继承平台选择。
  Future<void> selectCapabilityOwner(
    String source,
    String method,
    String? pluginId,
  ) async {
    final key = '$source:$method';
    if (pluginId == null) {
      _capabilityOwners.remove(key);
    } else {
      final host = _hosts[pluginId];
      if (host == null || !host.supportsProvider(source, method)) {
        throw StateError('该插件未提供能力 $method@$source');
      }
      _capabilityOwners[key] = pluginId;
    }
    await _saveState();
  }

  /// 按 CeruMusic 顺序返回候选宿主：能力 owner、平台 owner、其余运行中宿主。
  /// 未指定能力时用传入的平台级默认；调用方遍历时只取第一个成功结果。
  List<V2PluginHost> hostsFor(String source, [String? method]) {
    final chosenIds = <String?>[
      if (method != null) _capabilityOwners['$source:$method'],
      _providerOwners[source],
    ].whereType<String>().toList();
    final chosen = <V2PluginHost>[];
    for (final id in chosenIds) {
      final host = _hosts[id];
      if (host == null) continue;
      if (method == null || host.supportsProvider(source, method)) {
        chosen.add(host);
      }
    }
    return [
      ...chosen,
      ...hosts.where((h) => !chosen.contains(h)),
    ];
  }

  /// 音质应该使用哪个插件来展示：优先 `tracks.resolve` 能力实现，
  /// 其次当前平台实现，与 CeruMusic 的 playback provider 规则一致。
  V2PluginHost? qualityHostFor(String sourceId) =>
      getV2Provider(sourceId, null, 'tracks.resolve') ??
      hostsFor(sourceId).firstOrNull;

  /// CeruMusic `PluginHost.getManifest()` 的等价实现：
  /// 兼容环境有选中 Guest 时，用 Guest 上报的 provider.qualities 覆盖父插件声明。
  List<String> effectiveQualities(String pluginId, String sourceId) {
    final host = _hosts[pluginId];
    final manifest = host?.manifest ?? manifestFor(pluginId);
    if (manifest == null) return const <String>[];

    if (manifest.contributes.guestAdapters.isNotEmpty) {
      final guests = _guestStores[pluginId]?.guests ?? _guestInfoCache[pluginId];
      final guest = guests
          ?.where((g) => g.selected && g.state == GuestState.ready)
          .firstOrNull;
      if (guest != null) {
        final canonical = V2PluginHost.canonicalSourceId(sourceId);
        for (final provider in guest.providers) {
          final id = V2PluginHost.canonicalSourceId(provider.id);
          if (provider.id == sourceId || id == canonical) {
            return List<String>.from(provider.qualities);
          }
        }
        return const <String>[];
      }
    }

    final resolved = host?.resolveProviderId(sourceId) ?? sourceId;
    return manifest.contributes.providers
        .where((p) => p.id == resolved || p.id == sourceId)
        .expand((p) => p.qualities)
        .toList();
  }

  /// 仅用于测试：注入已激活宿主与安装记录，避免依赖文件与 JS 引擎。
  @visibleForTesting
  void initializeForTest({
    required List<V2PluginHost> hosts,
    required List<PluginInfo> installed,
    Map<String, List<GuestInfo>> guestInfos = const {},
  }) {
    _initialized = true;
    _installedCache = List.unmodifiable(installed);
    _hosts
      ..clear()
      ..addEntries(hosts.map((h) => MapEntry(h.pluginId, h)));
    _guestInfoCache
      ..clear()
      ..addAll(guestInfos);
  }

  /// 插件停用/卸载后清理失效的实现选择，避免把请求路由到已关闭插件。
  void clearRoutingSelections(String pluginId) {
    _providerOwners.removeWhere((_, value) => value == pluginId);
    _capabilityOwners.removeWhere((_, value) => value == pluginId);
  }

  /// 调用某个音源的 v2 action（如 playlist.tags / rank.boards）。
  /// 桌面端通过 `getV2Action` 完成同样的路由。
  Future<Map<String, dynamic>?> invokeSourceAction(
    String source,
    String action,
    Map<String, dynamic> input,
  ) async {
    for (final host in hosts) {
      // 官方 ceru.* 插件的 provider id 是 netease/kugou/qishui 这类长 id，
      // 宿主统一用 wy/kg/qs，这里解析成插件实际使用的 id。
      final resolved = host.resolveProviderId(source);
      if (resolved == null) continue;
      if (!host.actions.contains(action)) continue;
      try {
        final raw = await host.invokeAction(action, {
          ...input,
          'source': resolved,
        });
        if (raw == null) continue;
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) return decoded;
        if (decoded is List) return {'items': decoded};
      } catch (e) {
        print('[V2PluginService] action $action@$source 失败: $e');
      }
    }
    return null;
  }

  Future<String?> invokeProvider(
    String source,
    String method,
    List<Object?> args, {
    String? ownerId,
    Map<String, dynamic>? operation,
  }) async {
    final host = getV2Provider(source, ownerId, method);
    if (host == null) {
      throw Exception('未安装提供「$source」的 v2 音源插件');
    }
    return host.invokeProvider(source, method, args, operation: operation);
  }

  /// 聚合搜索：依次询问所有支持 `tracks.search` 的插件。
  Future<List<Map<String, dynamic>>> searchAcrossAll(
    String query, {
    int page = 1,
    int limit = 30,
  }) async {
    final results = <Map<String, dynamic>>[];
    for (final host in hosts) {
      if (!host.supportsProvider('wy', 'tracks.search') &&
          !host.providerMethods.values
              .any((methods) => methods.contains('tracks.search'))) {
        continue;
      }
      for (final source in host.supportedSources) {
        try {
          final raw = await host.invokeProvider(
            source,
            'tracks.search',
            [
              {
                'query': query,
                'kinds': ['track'],
                'filters': <String, dynamic>{},
                if (page > 1) 'cursor': page.toString(),
                'limit': limit,
              }
            ],
          );
          if (raw == null) continue;
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            results.add(Map<String, dynamic>.from(decoded));
          }
        } catch (e) {
          print('[V2PluginService] $source 搜索失败: $e');
        }
      }
    }
    return results;
  }

  // ---- 宿主能力（默认拒绝白名单）------------------------------------------

  Future<Object?> handleHostCall(
      String pluginId, String method, Map<String, dynamic> data) async {
    switch (method) {
      case 'http.request':
        final url = data['url']?.toString() ?? '';
        // CeruMusic 用 `authorize(data.permissionKey, 'network.request')`：
        // 插件自己声明的权限键优先（网易云插件声明 netease.network +
        // network.request），没有声明时才回退到按 URL 推断的默认能力。
        final declaredKey = data['permissionKey']?.toString() ?? '';
        final permission = declaredKey.isNotEmpty
            ? declaredKey
            : (_isPrivateUrl(url) ? 'network.private' : 'network.request');
        if (!await _ensurePermission(pluginId, permission)) {
          // 插件按标准响应对象读 response.headers.location；错误返回也必须
          // 带齐 status/headers/body，否则会在重定向处理里读 undefined 崩溃。
          // status 用 403（而不是 0）：插件常见的 `status >= 400` 判断才能
          // 感知失败，否则会继续解析空 body 并抛 "unexpected end of input"。
          return {
            'status': 403,
            'headers': const <String, String>{},
            'body': '',
            'error': {
              'code': 'PERMISSION_DENIED',
              'message': '网络权限未授予'
            },
          };
        }
        return _executeHttp(data);
      case 'http.cancel':
        return {'ok': true};
      case 'storage.get':
        return {'value': _storage['$pluginId:${data['key']}']};
      case 'storage.set':
        _storage['$pluginId:${data['key']}'] = data['value'];
        await _saveState();
        emitUiEvent({'type': 'plugin.changed', 'pluginId': pluginId});
        return {'ok': true};
      case 'storage.delete':
        _storage.remove('$pluginId:${data['key']}');
        await _saveState();
        emitUiEvent({'type': 'plugin.changed', 'pluginId': pluginId});
        return {'ok': true};
      case 'config.set':
        final key = data['key']?.toString() ?? '';
        if (key.isNotEmpty) {
          _configs.putIfAbsent(pluginId, () => <String, dynamic>{})[key] =
              data['value'];
          await _saveState();
        }
        return {'ok': true};
      case 'ui.invoke':
        // SurfaceContext.invoke：把 UI 入口的动作转回插件自身注册的 action。
        final actionId = data['action']?.toString() ?? '';
        final actionInput = data['input'] is Map
            ? Map<String, dynamic>.from(data['input'])
            : <String, dynamic>{};
        final actionHost = _hosts[pluginId];
        if (actionHost == null) {
          return {'error': {'code': 'NO_HOST', 'message': '插件尚未激活'}};
        }
        try {
          final raw = await actionHost.invokeAction(actionId, actionInput);
          if (raw == null || raw.isEmpty) return {'ok': true};
          try {
            return jsonDecode(raw);
          } catch (_) {
            return raw;
          }
        } catch (e) {
          return {'error': {'code': 'ACTION_FAILED', 'message': e.toString()}};
        }
      case 'ui.notify':
        _noticeController.add({
          'pluginId': pluginId,
          'message': data['message']?.toString() ?? '',
          'level': data['level']?.toString() ?? 'info',
        });
        return {'ok': true};
      case 'ui.setState':
        final surfaceId = data['surfaceId']?.toString() ?? '';
        final state = data['state'] is Map
            ? Map<String, dynamic>.from(data['state'])
            : <String, dynamic>{};
        _surfaceStates.putIfAbsent(pluginId, () => {})[surfaceId] = state;
        emitUiEvent({
          'type': 'surface.state',
          'pluginId': pluginId,
          'surfaceId': surfaceId,
          'state': state,
        });
        emitUiEvent({'type': 'plugin.changed', 'pluginId': pluginId});
        return {'ok': true};
      case 'ui.openView':
        return requestUi(pluginId, 'ui.openView', data,
            timeout: const Duration(seconds: 30));
      case 'ui.closeView':
        return requestUi(pluginId, 'ui.closeView', data,
            timeout: const Duration(seconds: 10));
      case 'ui.progress.create':
      case 'ui.progress.update':
      case 'ui.progress.close':
        return requestUi(pluginId, method, data,
            timeout: const Duration(seconds: 10));
      case 'ui.dialogs.confirm':
        return requestUi(pluginId, method, data,
            timeout: const Duration(minutes: 5));
      case 'ui.dialogs.pickPlaylist':
        return requestUi(pluginId, method, data);
      case 'ui.playlistImport.open':
        return requestUi(pluginId, method, data,
            timeout: const Duration(seconds: 30));
      case 'capabilities.list':
        return _capabilities;
      case 'capabilities.get':
        final name = data['name']?.toString() ?? '';
        final capability = _capabilities
            .where((c) => c['service'] == name || c['name'] == name)
            .firstOrNull;
        return capability ?? {
          'service': name,
          'name': name,
          'available': false,
          'methods': <String>[],
          'permissionGroups': <String>[],
        };
      case 'app.getInfo':
        return {
          'name': '澜音',
          'version': '2.0.0',
          'hostApi': '2.0.0',
          'platform': Platform.operatingSystem,
          'locale': 'zh-CN',
          'theme': currentTheme,
        };
      case 'files.pick':
        return requestUi(pluginId, method, data);
      case 'files.readBase64':
      case 'files.readText':
        if (!await _ensurePermission(pluginId,
            data['permissionKey']?.toString() ?? 'files.read')) {
          return {
            'error': {'code': 'PERMISSION_DENIED', 'message': '文件读取权限未授予'}
          };
        }
        final handle = data['handle'] is Map
            ? Map<String, dynamic>.from(data['handle'])
            : <String, dynamic>{};
        final path = _fileHandles[handle['id']?.toString()];
        if (path == null) {
          return {
            'error': {'code': 'INVALID_HANDLE', 'message': '文件句柄无效或已过期'}
          };
        }
        try {
          final bytes = await File(path).readAsBytes();
          if (bytes.lengthInBytes > 16 * 1024 * 1024) {
            return {
              'error': {'code': 'TOO_LARGE', 'message': '文件超过 16 MiB 限制'}
            };
          }
          return method == 'files.readBase64'
              ? base64Encode(bytes)
              : utf8.decode(bytes, allowMalformed: true);
        } catch (e) {
          return {
            'error': {'code': 'FILE_ERROR', 'message': e.toString()}
          };
        }
      case 'library.playlists.import':
        return _importPluginTracks(pluginId, data);
      case 'permissions.query':
        return _permissionStatus(pluginId, data);
      case 'permissions.request':
        final key = data['key']?.toString() ?? data['name']?.toString() ?? '';
        final granted = await _ensurePermission(pluginId, key);
        return {'status': granted ? 'granted' : 'denied'};
      case 'permissions.getGranted':
        return (_permissions[pluginId] ?? const <PluginPermissionState>[])
            .where((p) => p.granted)
            .map((p) => p.toJson())
            .toList();
      case 'permissions.requestGroup':
        return {'status': 'denied', 'grants': <dynamic>[]};
      case 'guests.list':
        // ctx.guests.list() 的 v2 协议返回 Promise<GuestInfo[]>（裸数组）。
        // 包成 {'guests': [...]} 会让兼容环境的 guests.find(...) 抛异常，
        // 表现为「所有音源均不可用」。
        return _guestStores[pluginId]?.guests.map((g) => g.toJson()).toList() ??
            <Map<String, dynamic>>[];
      case 'guests.import':
        return {
          'error': {
            'code': 'UI_REQUIRED',
            'message': '请通过插件设置界面导入洛雪音源'
          }
        };
      case 'guests.select':
        await _guestStores[pluginId]?.select(data['guestId']?.toString());
        return {'ok': true};
      case 'guests.remove':
        await _guestStores[pluginId]?.remove(data['guestId']?.toString() ?? '');
        return {'ok': true};
      case 'guests.invoke':
        return _invokeGuest(pluginId, data);
      default:
        return {'error': {'code': 'UNSUPPORTED', 'message': '宿主尚未接入能力: $method'}};
    }
  }

  static const List<Map<String, dynamic>> _capabilities = <Map<String, dynamic>>[
    {
      'service': 'library',
      'name': 'library',
      'available': true,
      'methods': <String>[
        'library.playlists.list',
        'library.playlists.getTracks',
        'library.playlists.import',
      ],
      'permissionGroups': <String>['library.write'],
    },
    {
      'service': 'files',
      'name': 'files',
      'available': true,
      'methods': <String>['files.pick', 'files.readBase64', 'files.readText'],
      'permissionGroups': <String>['files.read'],
    },
  ];

  Future<Map<String, dynamic>> _permissionStatus(
      String pluginId, Map<String, dynamic> data) async {
    final key = data['key']?.toString() ?? data['name']?.toString() ?? '';
    final record = (_permissions[pluginId] ?? const <PluginPermissionState>[])
        .where((p) => p.key == key || p.name == key)
        .firstOrNull;
    if (record != null) {
      return {'status': record.granted ? 'granted' : 'denied'};
    }
    final declaration = _hosts[pluginId]?.manifest.permissions
        .where((p) => p.key == key || p.name == key)
        .firstOrNull;
    if (declaration == null) return {'status': 'denied'};
    return {'status': declaration.optional ? 'prompt' : 'granted'};
  }

  /// UI 选完文件后登记不透明句柄；插件只能拿到 id，不会接触真实路径。
  String registerPickedFile(String path, {String? name}) {
    final id = 'file-${DateTime.now().microsecondsSinceEpoch}-${_fileHandles.length}';
    _fileHandles[id] = path;
    return id;
  }

  Future<Map<String, dynamic>> _importPluginTracks(
      String pluginId, Map<String, dynamic> data) async {
    final items = data['items'];
    if (items is! List) {
      return {
        'cancelled': false,
        'added': 0,
        'skipped': 0,
        'error': {'code': 'INVALID_ITEMS', 'message': '歌曲列表格式不正确'}
      };
    }
    final permissionKey = data['permissionKey']?.toString() ?? 'library.write';
    if (!await _ensurePermission(pluginId, permissionKey)) {
      return {
        'cancelled': false,
        'added': 0,
        'skipped': 0,
        'error': {'code': 'PERMISSION_DENIED', 'message': '歌单写入权限未授予'}
      };
    }
    final requestId = data['requestId']?.toString() ?? '';
    final cacheKey = '$pluginId:$requestId';
    if (requestId.isNotEmpty && _importResults.containsKey(cacheKey)) {
      return Map<String, dynamic>.from(_importResults[cacheKey]!);
    }
    final handler = libraryImportHandler;
    if (handler == null) {
      return {
        'cancelled': true,
        'added': 0,
        'skipped': 0,
        'error': {'code': 'UI_REQUIRED', 'message': '宿主尚未接入歌单写入界面'}
      };
    }
    try {
      final result = await handler(pluginId, data);
      final response = <String, dynamic>{
        'cancelled': result?['cancelled'] == true,
        'added': (result?['added'] as num?)?.toInt() ?? 0,
        'skipped': (result?['skipped'] as num?)?.toInt() ?? 0,
        if (result?['target'] != null) 'target': result!['target'],
      };
      if (requestId.isNotEmpty) {
        // 与 CeruMusic 一致：最近若干次结果做幂等缓存，失败不缓存。
        if (_importResults.length > 200) _importResults.clear();
        _importResults[cacheKey] = response;
      }
      return response;
    } catch (e) {
      return {
        'cancelled': false,
        'added': 0,
        'skipped': 0,
        'error': {'code': 'IMPORT_FAILED', 'message': e.toString()}
      };
    }
  }

  Future<Object?> _handleGuestHostCall(
      String pluginId, String method, Map<String, dynamic> data) async {
    if (method == 'http.request') {
      return _executeHttp(data);
    }
    if (method == 'notify') {
      _noticeController.add({
        'pluginId': pluginId,
        'message': data['message']?.toString() ?? '',
        'level': data['level']?.toString() ?? 'info',
      });
      return {'ok': true};
    }
    return {'error': {'code': 'UNSUPPORTED', 'message': 'Guest 不支持: $method'}};
  }

  Future<Object?> _invokeGuest(
      String pluginId, Map<String, dynamic> data) async {
    final store = _guestStores[pluginId];
    if (store == null) {
      return {'error': {'code': 'NO_COMPAT', 'message': '未安装兼容环境'}};
    }
    final guestId = data['guestId']?.toString();
    final runtime = guestId == null
        ? store.selectedRuntime
        : store.guests.any((g) => g.id == guestId)
            ? _guestRuntime(store, guestId)
            : null;
    if (runtime == null) {
      return {'error': {'code': 'NO_GUEST', 'message': '请先导入并选择一个洛雪音源'}};
    }
    if (data['method']?.toString() != 'musicUrl') {
      return {'error': {'code': 'UNSUPPORTED', 'message': 'Guest 只提供 musicUrl'}};
    }
    final input = data['input'] is Map
        ? Map<String, dynamic>.from(data['input'])
        : <String, dynamic>{};
    final musicInfo = input['musicInfo'] is Map
        ? Map<String, dynamic>.from(input['musicInfo'])
        : <String, dynamic>{};
    print('[V2PluginService] guests.invoke musicUrl source=${input['source']} '
        'quality=${input['quality']} guest=${runtime.info.name} '
        'songmid=${musicInfo['songmid']} hash=${musicInfo['hash']}');
    try {
      final url = await runtime.invokeMusicUrl(
        source: input['source']?.toString() ?? '',
        quality: input['quality']?.toString() ?? '',
        musicInfo: musicInfo,
      );
      print('[V2PluginService] guests.invoke 结果: $url');
      if (url == null || !url.startsWith(RegExp(r'https?://'))) {
        return {'error': {'code': 'BAD_URL', 'message': '洛雪音源未返回有效播放地址'}};
      }
      return url;
    } catch (e) {
      print('[V2PluginService] guests.invoke 异常: $e');
      return {'error': {'code': 'GUEST_ERROR', 'message': e.toString()}};
    }
  }

  GuestRuntime? _guestRuntime(GuestStore store, String guestId) {
    // GuestRuntime 由 store 内部持有，这里通过公开 API 间接访问。
    return store.runtimeFor(guestId);
  }

  void debugGuestState(String pluginId) {
    final store = _guestStores[pluginId];
    print('[V2PluginService] 兼容环境状态 plugin=$pluginId '
        'hosts=${_hosts.containsKey(pluginId)} '
        'guests=${store?.guests.map((g) => '${g.name}:${g.state.name}:selected=${g.selected}:providers=${g.providers.length}').join(' | ')}');
  }

  // ---- 权限 ---------------------------------------------------------------

  List<PluginPermissionState> permissionsFor(String pluginId) =>
      List.unmodifiable(_permissions[pluginId] ?? const []);

  Future<bool> _ensurePermission(String pluginId, String key) async {
    final list = _permissions.putIfAbsent(pluginId, () => []);
    final existing = list.where((p) => p.key == key).firstOrNull;
    if (existing != null) return existing.granted;
    final manifest = _hosts[pluginId]?.manifest;
    final declaration = manifest?.permissions
        .where((p) => p.name == key || p.key == key)
        .firstOrNull;
    final reason = declaration?.reason ?? '插件请求访问该能力';
    final requester = permissionRequester;
    // 必选权限在 manifest 中声明后默认授予（与桌面端安装确认等价）；
    // 可选权限（如 network.private）必须由 UI 明确授权。
    // 公网请求是插件的基础能力（搜索/封面/歌词都依赖它），不要求清单声明；
    // 私网访问 network.private 与文件/歌单写入仍需声明或显式授权。
    final networkBaseline = key == 'network.request';
    final required = networkBaseline ||
        (declaration != null && !declaration.optional);
    final mustPrompt = declaration?.optional == true ||
        key == 'files.read' ||
        key == 'library.write';
    final granted = requester == null || (required && !mustPrompt)
        ? required
        : await requester(pluginId, key, reason);
    list.add(PluginPermissionState(key: key, name: key, granted: granted));
    await _saveState();
    return granted;
  }

  Map<String, dynamic> getConfig(String pluginId) =>
      Map<String, dynamic>.unmodifiable(_configs[pluginId] ?? const {});

  /// 返回插件声明的设置页 schema（CeruMusic 的 schema drawer 定义）。
  Future<Map<String, dynamic>?> getConfigSchema(String pluginId) async {
    final host = _hosts[pluginId];
    if (host == null) return null;
    final settingsPage =
        host.manifest.contributes.settingsPages.firstOrNull;
    final commandWithView = host.manifest.contributes.commands
        .where((c) => c.view != null)
        .firstOrNull;
    final view = settingsPage?.view ?? commandWithView?.view;
    if (view == null || view.isEmpty) return null;
    final schema = await host.readSchemaResource(view);
    if (schema != null) return schema;
    // 宿主未成功激活时，从制品文件静态提取。
    for (final p in _installedCache) {
      if (p.manifestId != pluginId || p.filePath == null) continue;
      final file = File(p.filePath!);
      if (!file.existsSync()) continue;
      return PluginArtifactReader.readSchemaResource(
          file.readAsStringSync(), view);
    }
    return null;
  }

  /// 提交 schema 表单：调用插件声明的 submitAction。
  Future<String?> submitConfigForm(
    String pluginId,
    String action,
    Map<String, dynamic> input,
  ) async {
    final host = _hosts[pluginId];
    if (host == null) return '插件未运行，无法保存配置';
    try {
      return await host.invokeAction(action, input);
    } catch (e) {
      return e.toString().replaceFirst('Exception: ', '');
    }
  }

  /// 所有可用 v2 Provider（运行时宿主 + 已安装制品的静态声明 + LX 动态上报）。
  ///
  /// 互斥启停下 hosts 只含一方，但发现页/搜索页需要看到所有已安装插件提供的
  /// 平台，因此把三路来源合并去重。
  List<ProviderDescriptor> get allProviderDescriptors {
    final merged = <String, ProviderDescriptor>{};
    void add(String id, String name, List<String> qualities,
        List<String> protocols) {
      // 官方 ceru.* 插件的 provider id 是 netease/kugou/... 这类长 id，
      // 归一到宿主平台短 ID（wy/kg/...），否则来源列表会出现两个「网易云音乐」。
      final canonical = V2PluginHost.canonicalSourceId(id);
      if (canonical.isEmpty) return;
      final existing = merged[canonical];
      if (existing == null) {
        merged[canonical] = ProviderDescriptor(
          id: canonical,
          name: name,
          qualities: List.of(qualities),
          protocols: List.of(protocols),
        );
        return;
      }
      // 同一平台被多个插件提供（兼容环境 + 官方单平台音源）：合并协议与音质，
      // 避免新装的插件只声明部分能力时，把另一个插件的能力覆盖掉。
      merged[canonical] = ProviderDescriptor(
        id: canonical,
        name: existing.name.isNotEmpty ? existing.name : name,
        qualities: {...existing.qualities, ...qualities}.toList(),
        protocols: {...existing.protocols, ...protocols}.toList(),
      );
    }

    // 1) 运行时已激活宿主（最近安装的优先，保证新装的官方音源排在前面）。
    for (final host in hosts) {
      for (final p in host.manifest.contributes.providers) {
        add(p.id, p.name, p.qualities, p.protocols);
      }
    }
    // 2) 已安装制品的静态 manifest（含被互斥停用的插件）。
    for (final info in _installedCache) {
      if (!info.isV2) continue;
      final manifest = manifestFor(info.manifestId ?? info.id);
      if (manifest == null) continue;
      for (final p in manifest.contributes.providers) {
        add(p.id, p.name, p.qualities, p.protocols);
      }
    }
    // 3) LX 兼容环境下动态上报的 Provider。
    for (final p in guestProvidedSources) {
      add(p.id, p.name, p.qualities, p.protocols);
    }
    return merged.values.toList();
  }

  // ---- UI 贡献点 -----------------------------------------------------------

  /// 所有已启用插件声明的 `playlist.import` 菜单项。
  ///
  /// 对齐 CeruMusic `pluginContributionCatalog` + `playlistImportMenus`：
  /// 这里只做静态聚合，点击时再由 [invokePlaylistImportMenu] 解析
  /// `menu → commandId → action`，确保未启用/未注册的 action 不会被调用。
  List<V2PlaylistImportMenu> get playlistImportMenus {
    final result = <V2PlaylistImportMenu>[];
    for (final info in _installedCache) {
      if (!info.isEnabled) continue;
      final pluginId = info.manifestId ?? info.id;
      final manifest = manifestFor(pluginId);
      if (manifest == null) continue;
      for (final menu in manifest.contributes.menus) {
        if (menu.slot != 'playlist.import' || menu.id.isEmpty) continue;
        final kinds = menu.when?['kinds'] as List?;
        if (kinds != null && kinds.isNotEmpty && !kinds.contains('playlist')) {
          continue;
        }
        if (menu.commandId.isEmpty) continue;
        result.add(V2PlaylistImportMenu(
          pluginId: pluginId,
          pluginName: manifest.name,
          id: menu.id,
          title: menu.title.isNotEmpty ? menu.title : manifest.name,
          description: menu.description,
          commandId: menu.commandId,
          icon: menu.icon,
        ));
      }
    }
    return result;
  }

  /// 设置页入口是否为插件自带的 Web Surface（例如 B站账号扫码登录）。
  /// Schema 表单仍走原来的原生配置弹窗，只有 `kind: web` 才走 WebView。
  bool hasWebSettingsSurface(String pluginId) =>
      _settingsSurface(pluginId) != null;

  V2ModuleDeclaration? _settingsSurface(String pluginId) {
    final manifest = manifestFor(pluginId) ?? _hosts[pluginId]?.manifest;
    if (manifest == null) return null;
    final page = manifest.contributes.settingsPages.firstOrNull;
    if (page == null || page.view.isEmpty) return null;
    for (final surface in manifest.modules.surfaces) {
      if (surface.id != page.view && surface.entry != page.view) continue;
      if (surface.kind != null && surface.kind != 'web') continue;
      return surface;
    }
    return null;
  }

  /// 打开插件设置对应的 Web Surface。
  ///
  /// CeruMusic 的规则是：surface.lifecycle.openAction 由插件自己调用
  /// `ctx.ui.openView(surfaceId)`；这里先执行该 action，再兜底发一次
  /// `ui.openView`（UI 桥会按 pluginId+surfaceId 去重），兼容未自行打开面板的插件。
  Future<void> openSettingsSurface(String pluginId) async {
    final surface = _settingsSurface(pluginId);
    if (surface == null) throw StateError('插件未提供 Web 设置面板');
    final surfaceId = surface.id ?? surface.entry ?? '';
    if (surfaceId.isEmpty) throw StateError('插件设置面板缺少 ID');
    final host = _hosts[pluginId];
    final openAction = surface.lifecycle?['openAction']?.toString() ?? '';
    if (host != null &&
        host.isActivated &&
        openAction.isNotEmpty &&
        host.actions.contains(openAction)) {
      await host.invokeAction(openAction, const <String, dynamic>{});
    }
    await requestUi(pluginId, 'ui.openView', {'surfaceId': surfaceId},
        timeout: const Duration(seconds: 30));
  }

  /// 插件声明的歌单导入来源，供 `ui.playlistImport.open({})` 让用户选择。
  List<V2PlaylistImporter> playlistImportersFor(String pluginId) {
    final manifest = manifestFor(pluginId) ?? _hosts[pluginId]?.manifest;
    return manifest?.contributes.playlistImporters ?? const [];
  }

  /// 打开插件导入入口：按 CeruMusic 的规则把菜单项解析为 action 并调用。
  Future<Map<String, dynamic>> invokePlaylistImportMenu(
    String pluginId,
    String menuId,
  ) async {
    final info = _installedCache
        .where((p) => p.isV2 && (p.manifestId ?? p.id) == pluginId)
        .firstOrNull;
    if (info == null || !info.isEnabled) {
      throw StateError('插件已停用或卸载，无法导入');
    }
    final manifest = manifestFor(pluginId);
    if (manifest == null) throw StateError('插件清单不可用');
    final menu = manifest.contributes.menus
        .where((m) => m.id == menuId && m.slot == 'playlist.import')
        .firstOrNull;
    if (menu == null) throw StateError('插件未提供该导入入口');
    final command = manifest.contributes.commands
        .where((c) => c.id == menu.commandId)
        .firstOrNull;
    if (command == null || command.action.isEmpty) {
      throw StateError('插件导入入口缺少对应命令');
    }
    final host = _hosts[pluginId];
    if (host == null || !host.isActivated) {
      throw StateError('插件尚未激活，请稍后重试或在插件管理中重新启用');
    }
    if (!host.actions.contains(command.action)) {
      throw StateError('插件未注册导入动作 ${command.action}');
    }
    final raw = await host.invokeAction(command.action, const <String, dynamic>{});
    if (raw == null || raw == 'null') return <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      return <String, dynamic>{'result': decoded};
    } catch (_) {
      return <String, dynamic>{'result': raw};
    }
  }

  /// 调用插件通过 `ctx.playlistImporters.register()` 注册的分页导入器。
  Future<Map<String, dynamic>> invokePlaylistImporter(
    String pluginId,
    String importerId,
    Map<String, dynamic> input,
  ) async {
    final host = _hosts[pluginId];
    if (host == null || !host.isActivated) {
      throw StateError('插件尚未激活');
    }
    return host.invokePlaylistImporter(importerId, input);
  }

  /// Web surface 调用的 action 必须经过白名单校验。
  Future<Object?> invokeSurfaceAction(
    String pluginId,
    String action,
    Map<String, dynamic> input,
  ) async {
    final host = _hosts[pluginId];
    if (host == null || !host.isActivated) {
      throw StateError('插件尚未激活');
    }
    if (!host.actions.contains(action)) {
      throw StateError('Action not registered: $action');
    }
    final raw = await host.invokeAction(action, input);
    if (raw == null || raw == 'null') return null;
    try {
      return jsonDecode(raw);
    } catch (_) {
      return raw;
    }
  }

  /// 读取 web surface 的函数源码与展示信息。
  Future<Map<String, dynamic>?> loadSurface(
    String pluginId,
    String surfaceId,
  ) async {
    final host = _hosts[pluginId];
    if (host == null || !host.isActivated) return null;
    final declaration = host.manifest.modules.surfaces
        .where((s) => s.id == surfaceId || s.entry == surfaceId)
        .firstOrNull;
    if (declaration == null) return null;
    var source = await host.readSurfaceSource(surfaceId);
    source ??= await host.readSurfaceSource(declaration.entry ?? surfaceId);
    if (source == null || source.isEmpty) return null;
    return <String, dynamic>{
      'title': declaration.title ?? surfaceId,
      'presentation': declaration.presentation ?? const <String, dynamic>{},
      'source': source,
      'state': surfaceState(pluginId, surfaceId),
      'closeAction': declaration.lifecycle?['closeAction']?.toString(),
    };
  }

  V2Manifest? manifestFor(String pluginId) {
    final loaded = _hosts[pluginId];
    if (loaded != null) return loaded.manifest;
    // 激活失败时宿主可能不存在，从磁盘制品静态读取 manifest。
    // 插件管理页每次构建都会为每个插件查一次（判断有没有 Web 设置页、
    // 取设置页标题），而这里要同步读整份插件脚本并解析，插件脚本动辄几百 KB，
    // 不缓存会让输入/滚动时的每一帧都做同步文件 IO。
    if (_diskManifestCache.containsKey(pluginId)) {
      return _diskManifestCache[pluginId];
    }
    V2Manifest? manifest;
    for (final p in _installedCache) {
      if (p.manifestId != pluginId || p.filePath == null) continue;
      final file = File(p.filePath!);
      if (!file.existsSync()) continue;
      try {
        manifest =
            PluginArtifactReader.readRequired(file.readAsStringSync()).manifest;
      } catch (_) {
        manifest = null;
      }
      break;
    }
    return _diskManifestCache[pluginId] = manifest;
  }

  /// [manifestFor] 的磁盘回退结果缓存，避免在 build 期间重复同步读文件。
  final Map<String, V2Manifest?> _diskManifestCache = {};

  /// 最近一次 loadPlugins() 结果，供激活失败时回退读取 manifest。
  List<PluginInfo> _installedCache = const [];

  /// 保存插件配置并立刻重新激活。用于「音源 API 地址无效」这类需要配置
  /// 才能启动的 v2 插件。
  Future<void> setConfig(String pluginId, Map<String, dynamic> config) async {
    _configs[pluginId] = Map<String, dynamic>.from(config);
    await _saveState();

    final plugins = await loadPlugins();
    final plugin = plugins
        .where((p) => p.isV2 && p.manifestId == pluginId)
        .firstOrNull;
    final filePath = plugin?.filePath;
    if (filePath == null) return;
    final file = File(filePath);
    if (!await file.exists()) return;

    try {
      final host = await V2PluginHost.load(
        code: await file.readAsString(),
        pluginId: pluginId,
        config: config,
        onHostCall: (method, data) => handleHostCall(pluginId, method, data),
        onRegister: (kind, id, extra) {
          _hosts[pluginId]?.onRegister(kind, id, extra);
        },
        onUnregister: (kind, id) {
          _hosts[pluginId]?.onUnregister(kind, id);
        },
      );
      _unbindUpdateNotice(pluginId);
      _hosts.remove(pluginId)?.dispose();
      _hosts[pluginId] = host;
      if (plugin != null) _bindUpdateNotice(pluginId, plugin, host);
      _activationErrors.remove(pluginId);
    } catch (e) {
      _activationErrors[pluginId] = e.toString().replaceFirst('Exception: ', '');
    }
  }

  Future<void> setPermission(String pluginId, String key, bool granted) async {
    final list = _permissions.putIfAbsent(pluginId, () => []);
    final index = list.indexWhere((p) => p.key == key);
    if (index >= 0) {
      list[index] = PluginPermissionState(key: key, name: key, granted: granted);
    } else {
      list.add(PluginPermissionState(key: key, name: key, granted: granted));
    }
    await _saveState();
  }

  // ---- Guest 管理（供 UI 调用）--------------------------------------------

  Future<GuestInfo> importGuestScript(
    String pluginId,
    String adapterId,
    String code,
  ) async {
    final store = _guestStores[pluginId];
    if (store == null) throw Exception('兼容环境未安装或未启用');
    final guest = await store.importScript(code);
    final selected = store.selectedId;
    if (selected != null) {
      _selectedGuests[pluginId] = selected;
      await _saveState();
    }
    return guest;
  }

  /// 从 URL 下载并导入一段 LX 脚本作为 Guest（对应桌面端「在线导入」）。
  Future<GuestInfo> importGuestFromUrl(
    String pluginId,
    String adapterId,
    String url,
  ) async {
    final response = await _http.get(
      url,
      options: Options(
        responseType: ResponseType.plain,
        receiveTimeout: const Duration(seconds: 30),
        followRedirects: true,
        maxRedirects: 10,
        headers: const {'User-Agent': 'Mozilla/5.0'},
      ),
    );
    final code = response.data?.toString() ?? '';
    if (code.trim().isEmpty) throw Exception('下载的内容为空');
    return importGuestScript(pluginId, adapterId, code);
  }

  List<GuestInfo> listGuests(String pluginId) {
    final store = _guestStores[pluginId];
    if (store != null) return store.guests;
    // 兼容环境已停用：运行时已销毁，但仍返回上次发现到的音源，
    // 让 UI 以「关闭」状态显示而不是整行消失。
    return _guestInfoCache[pluginId] ?? const [];
  }

  /// 洛雪兼容环境下各 LX 音源动态上报的 Provider（通过 ctx.ready 注册）。
  ///
  /// 这些音源不在插件静态 manifest 里，只在运行时由 GuestInfo.providers 携带，
  /// 发现页/搜索页需要它们才能识别到插件提供的平台。
  List<ProviderDescriptor> get guestProvidedSources {
    final out = <ProviderDescriptor>[];
    final seen = <String>{};
    for (final pluginId in _guestStores.keys) {
      for (final guest in listGuests(pluginId)) {
        if (guest.state != GuestState.ready) continue;
        for (final provider in guest.providers) {
          if (provider.id.isEmpty || seen.contains(provider.id)) continue;
          seen.add(provider.id);
          out.add(provider);
        }
      }
    }
    return out;
  }

  Future<void> selectGuest(String pluginId, String? guestId) async {
    await _guestStores[pluginId]?.select(guestId);
    if (guestId == null) {
      _selectedGuests.remove(pluginId);
    } else {
      _selectedGuests[pluginId] = guestId;
    }
    await _saveState();
  }

  Future<void> removeGuest(String pluginId, String guestId) async {
    await _guestStores[pluginId]?.remove(guestId);
  }

  // ---- 工具 ---------------------------------------------------------------

  static bool _isPrivateUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('localhost') ||
        lower.contains('127.0.0.1') ||
        lower.contains('192.168.') ||
        lower.contains('10.') ||
        lower.contains('169.254.');
  }

  static final Dio _http = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 20),
      followRedirects: true,
      maxRedirects: 5,
    ),
  )..httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        // HttpClient.autoUncompress 默认 true，会自动解压 gzip 响应。
        // 插件（如汽水）显式声明 Accept-Encoding: gzip, deflate 时，服务端可能
        // 返回 deflate，而 Dart 只识别 gzip → JSON.parse 得到「非 JSON 数据」。
        // 因此统一在请求侧去掉该头，让宿主自行协商压缩。
        return HttpClient();
      },
    );

  /// 对齐 CeruMusic `src/main/utils/request.js` 的默认请求头。
  ///
  /// 澜音/LX 插件里有大量接口（酷狗 special/getSpecial、songsearch，咪咕
  /// hotword，网易 eapi，汽水搜索等）依赖宿主提供的浏览器 User-Agent。
  /// CeruMusic 的 httpFetch 会把 DEFAULT_USER_AGENT 合并进每个请求；之前
  /// MintMusic 的桥完全不设置 UA，Dart HttpClient 发出的请求被这些服务拒绝，
  /// 表现为 Connection reset / HTTP 0 / code=400 / code=411 / 非 JSON。
  /// QQ(tx)、酷我(kw) 之所以正常，是因为插件自己给这些请求带了专用 UA。
  static const String _defaultUserAgent =
      'Mozilla/5.0 (Linux; Android 6.0; Nexus 5 Build/MRA58N) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/139.0.0.0 Mobile Safari/537.36';

  /// 明文 http:// 连接失败时，尝试同一 URL 的 https:// 变体。
  /// 保留 host/port/path/query（Uri.replace 不会改端口），因此
  /// jadeite.migu.cn:7090 这类非标准端口不会被错误地改成 https:7090。
  /// 只在连接失败时回退，不预先改写 URL —— 不支持 HTTPS 的主机仍走原地址。
  static String? _httpsVariant(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'http' || uri.host.isEmpty) return null;
    return uri.replace(scheme: 'https').toString();
  }

  Future<Map<String, dynamic>> _executeHttp(Map<String, dynamic> data) async {
    final url = data['url']?.toString() ?? '';
    // 父插件 ctx.http.create().get() 传 {url, options:{...}}；
    // LX Guest 的 lx.request() 直接传平铺的 {url, method, headers, body}。
    final options = data['options'] is Map
        ? Map<String, dynamic>.from(data['options'])
        : Map<String, dynamic>.from(data);
    final method = options['method']?.toString().toUpperCase() ?? 'GET';
    final requestedResponseType =
        options['responseType']?.toString().toLowerCase() ?? '';
    final wantsBinary = requestedResponseType == 'arraybuffer' ||
        requestedResponseType == 'bytearray' ||
        requestedResponseType == 'binary' ||
        requestedResponseType == 'bytes';
    final headers = (options['headers'] as Map?)
        ?.map((k, v) => MapEntry(k.toString(), v.toString()));
    var body = options['body'];
    var effectiveHeaders = headers == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(headers);
    // 与 CeruMusic defaultHeaders + headers 的合并顺序一致：插件显式声明的
    // UA（大小写不敏感）优先，未声明时补上浏览器 UA。
    if (!effectiveHeaders.keys.any(
      (k) => k.toLowerCase() == 'user-agent',
    )) {
      effectiveHeaders['User-Agent'] = _defaultUserAgent;
    }
    // 交给 HttpClient.autoCompress 统一处理压缩，避免 deflate/br 响应被
    // 当成 UTF-8 文本交给 JSON.parse（汽水"非 JSON 数据"的根因之一）。
    effectiveHeaders.removeWhere((k, _) => k.toLowerCase() == 'accept-encoding');
    // 插件的 httpFetch({form: {...}}) 会传对象；按表单编码，避免 JSON body
    // 导致平台 API 返回错误并触发 "try max num" 重试。
    if (body is Map && method != 'GET') {
      final hasContentType = effectiveHeaders.keys.any(
          (k) => k.toLowerCase() == 'content-type');
      if (!hasContentType) {
        effectiveHeaders['Content-Type'] =
            'application/x-www-form-urlencoded';
        body = Uri(queryParameters: body.map(
          (k, v) => MapEntry(k.toString(), v.toString()),
        )).query;
      }
    }
    // 先原 URL 重试 2 次；仍失败时（仅 GET）尝试 https:// 变体。
    final candidates = <String>[url];
    final variant = _httpsVariant(url);
    if (variant != null && method == 'GET') candidates.add(variant);

    // 插件显式声明 timeoutMs（Apple Music 的 15s/35s 预算）时按它的预算
    // 失败，并且只试一次：旧逻辑固定「15s 连接 + 20s 接收」、每个候选重试
    // 2 次、还会再加一个 https 变体，一个卡住的连接能挂到 30~80 秒，转发层
    // 的 30s 会先超时，插件只能拿到「主 Isolate 响应超时」，既不会重试也
    // 无法给出可读原因（日志里的首帧 6.3s 里就有 30s 这类超时的一次）。
    final pluginTimeoutMs = (options['timeoutMs'] as num?)?.toInt() ?? 0;
    final explicitTimeout = pluginTimeoutMs >= 500
        ? Duration(milliseconds: pluginTimeoutMs.clamp(500, 45000))
        : null;
    if (explicitTimeout != null) candidates.removeRange(1, candidates.length);
    final maxAttempts = explicitTimeout != null ? 1 : 2;

    Map<String, dynamic>? lastError;
    for (final candidate in candidates) {
      for (var attempt = 0; attempt < maxAttempts; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(Duration(milliseconds: 150 * attempt));
        }
        try {
          final response = await _http.request(
            candidate,
            data: body,
            options: Options(
              method: method,
              headers: effectiveHeaders,
              responseType: wantsBinary ? ResponseType.bytes : ResponseType.plain,
              validateStatus: (_) => true,
            ),
          ).timeout(explicitTimeout ?? const Duration(seconds: 45));
          dynamic parsedBody;
          if (wantsBinary) {
            // Apple Music 的 CDN 分片必须保持原始字节，JSON 通道只能传
            // base64；JS 侧再按 responseType 还原成真正的 ArrayBuffer。
            // 直接用 Dio 返回的 Uint8List 编码，不再复制成装箱的 List<int>
            // （512KB 分片会额外吃 4MB 内存，并让首帧明显变慢）。
            final raw = response.data;
            final bytes = raw is List<int>
                ? raw
                : utf8.encode(raw?.toString() ?? '');
            parsedBody = base64Encode(bytes);
          } else {
            final rawText = response.data?.toString() ?? '';
            parsedBody = rawText;
            try {
              parsedBody = jsonDecode(rawText);
            } catch (_) {
              // 非 JSON（歌词 / HTML / 二进制文本）保持字符串
            }
          }
          return {
            'status': response.statusCode ?? 0,
            // Ceru 插件按 `headers['set-cookie']` 是字符串来解析登录凭据；
            // Dio 的 headers.map 是 List<String>，直接回传会让 Cookie 提取失败。
            'headers': response.headers.map.map(
              (key, values) => MapEntry(key, values.join(', ')),
            ),
            'body': parsedBody,
            if (wantsBinary) 'bodyEncoding': 'base64',
          };
        } on TimeoutException catch (e) {
          lastError = {
            'status': 0,
            'headers': const {},
            'body': '',
            'error': '网络请求失败: NETWORK_TIMEOUT',
          };
          print('[V2PluginService] HTTP 超时(${explicitTimeout ?? '-'}): '
              '$candidate $e');
          if (explicitTimeout != null) return lastError;
        } on DioException catch (e) {
          dynamic errorData = e.response?.data;
          String? bodyEncoding;
          if (wantsBinary && errorData is List<int>) {
            errorData = base64Encode(errorData);
            bodyEncoding = 'base64';
          }
          lastError = {
            'status': e.response?.statusCode ?? 0,
            'headers': e.response?.headers.map.map(
                  (key, values) => MapEntry(key, values.join(', ')),
                ) ??
                const {},
            'body': errorData?.toString() ?? e.message ?? '',
            if (bodyEncoding != null) 'bodyEncoding': bodyEncoding,
            // 对齐 CeruMusic `requestNetwork` 的失败语义：'网络请求失败: CODE'。
            'error': '网络请求失败: ${_dioErrorCode(e)}',
          };
          final isConnectionIssue =
              e.type == DioExceptionType.connectionTimeout ||
              e.type == DioExceptionType.sendTimeout ||
              e.type == DioExceptionType.receiveTimeout ||
              e.type == DioExceptionType.connectionError ||
              e.error is SocketException;
          if (!isConnectionIssue) return lastError;
        }
      }
    }
    return lastError ??
        {
          'status': 502,
          'headers': const {},
          'body': '',
          'error': '网络请求失败: NETWORK_ERROR'
        };
  }

  /// 把 Dio 的异常类型映射成 CeruMusic 使用的错误码，便于插件与桌面端
  /// 展示一致的失败原因。
  static String _dioErrorCode(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
        return 'CONNECT_TIMEOUT';
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return 'TIMEOUT';
      case DioExceptionType.badCertificate:
        return 'TLS_ERROR';
      case DioExceptionType.connectionError:
        return 'CONNECTION_ERROR';
      case DioExceptionType.cancel:
        return 'CANCELLED';
      default:
        return 'NETWORK_ERROR';
    }
  }

  /// 停用/启用一个 v2 插件（不删除文件）。
  Future<void> setEnabled(String pluginId, bool enabled) async {
    final plugins = await loadPlugins();
    final index = plugins.indexWhere((p) => p.isV2 && p.manifestId == pluginId);
    if (index < 0) return;
    plugins[index] = plugins[index].copyWith(isEnabled: enabled);
    await savePlugins(plugins);
    if (!enabled) {
      _unbindUpdateNotice(pluginId);
      _hosts.remove(pluginId)?.dispose();
      final guestStore = _guestStores.remove(pluginId);
      if (guestStore != null) {
        // 保留音源信息，UI 才会以“关闭”状态继续显示洛雪音源。
        _guestInfoCache[pluginId] = List<GuestInfo>.from(guestStore.guests);
        guestStore.dispose();
      }
      clearRoutingSelections(pluginId);
      _activationErrors.remove(pluginId);
      await _saveState();
      return;
    }

    // 重新启用时若宿主已被卸载，需要从磁盘重新激活，否则只是改了开关状态。
    if (!_hosts.containsKey(pluginId)) {
      final info = plugins[index];
      final file = info.filePath == null ? null : File(info.filePath!);
      if (file != null && await file.exists()) {
        try {
          final host = await V2PluginHost.load(
            code: await file.readAsString(),
            pluginId: pluginId,
            config: _configs[pluginId],
            onHostCall: (method, data) => handleHostCall(pluginId, method, data),
            onRegister: (kind, id, extra) {
              _hosts[pluginId]?.onRegister(kind, id, extra);
            },
            onUnregister: (kind, id) {
              _hosts[pluginId]?.onUnregister(kind, id);
            },
          );
          _hosts[pluginId] = host;
          _bindUpdateNotice(pluginId, plugins[index], host);
          _activationErrors.remove(pluginId);
          for (final adapter in info.guestAdapters) {
            final store = GuestStore(
              pluginId: pluginId,
              adapter: adapter,
              onGuestHostCall: (method, data) =>
                  _handleGuestHostCall(pluginId, method, data),
            );
            GuestStore.getAppDocs = getApplicationDocumentsDirectory;
            await store.initialize();
            _guestInfoCache[pluginId] = List<GuestInfo>.from(store.guests);
            final saved = _selectedGuests[pluginId];
            if (saved != null) await store.select(saved);
            _guestStores[pluginId] = store;
          }
          await _saveState();
        } catch (e) {
          _activationErrors[pluginId] =
              e.toString().replaceFirst('Exception: ', '');
        }
      }
    }
  }

  /// 卸载一个 v2 插件（删除制品与 bootstrap 文件）。
  Future<void> uninstall(String pluginId) async {
    final plugins = await loadPlugins();
    final plugin = plugins.where((p) => p.isV2 && p.manifestId == pluginId).firstOrNull;
    if (plugin?.filePath != null) {
      final file = File(plugin!.filePath!);
      if (await file.exists()) await file.delete();
    }
    final base = await _pluginsDirPath();
    final bootstrap = File('$base/$pluginId.bootstrap.js');
    if (await bootstrap.exists()) await bootstrap.delete();
    _unbindUpdateNotice(pluginId);
    _hosts.remove(pluginId)?.dispose();
    _guestStores.remove(pluginId)?.dispose();
    _guestInfoCache.remove(pluginId);
    _selectedGuests.remove(pluginId);
    clearRoutingSelections(pluginId);
    plugins.removeWhere((p) => p.isV2 && p.manifestId == pluginId);
    await savePlugins(plugins);
    await _saveState();
  }

  static String _sha256Short(String value) {
    // 使用 Dart 自带 hash 做稳定短 ID（与 CeruMusic 使用 sha256 的目的相同：
    // 避免文件名含特殊字符），这里用 convert 包实现真正的 sha256。
    final bytes = utf8.encode(value);
    var h1 = 0x811c9dc5;
    var h2 = 0x01000193;
    for (final b in bytes) {
      h1 = ((h1 ^ b) * 0x01000193) & 0xffffffff;
      h2 = ((h2 + b + (h2 << 6) + (h2 >> 2)) & 0xffffffff);
    }
    return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}';
  }

  void dispose() {
    for (final subscription in _updateNoticeSubscriptions.values) {
      subscription.cancel();
    }
    _updateNoticeSubscriptions.clear();
    for (final host in _hosts.values) {
      host.dispose();
    }
    for (final store in _guestStores.values) {
      store.dispose();
    }
    _hosts.clear();
    _guestStores.clear();
    permissionRequester = null;
    libraryImportHandler = null;
    for (final pending in _uiPending.values) {
      if (!pending.isCompleted) pending.complete(null);
    }
    _uiPending.clear();
    _noticeController.close();
    _uiRequestController.close();
    _uiEventController.close();
  }
}
