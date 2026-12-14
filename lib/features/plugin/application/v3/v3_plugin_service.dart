import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../settings/domain/models/plugin_info.dart';
import '../../data/v2/guest_store.dart';
import '../../data/v2/v2_plugin_host.dart';
import '../../data/v3/v3_artifact_reader.dart';
import '../../data/v3/v3_plugin_host.dart';
import '../../domain/v2/v2_models.dart';
import '../../platform/plugin_local_server.dart';
import '../../platform/plugin_wasm_service.dart';
import '../v2/v2_plugin_service.dart';
import 'v3_plugin_isolate_client.dart';

/// CeruMusic v3 插件编排服务。
///
/// 与 v2 完全隔离：独立存储键、独立运行时、独立授权记录。v2 服务仅在
/// `handleHostCall` 中作为 http/files/library 等通用能力的委托，不共享
/// 插件列表、路由选择或权限状态。
class V3PluginService {
  static const String _prefsKey = 'installed_v3_plugins';
  static const String _stateKey = 'v3_plugin_state';
  static const String _permissionsKey = 'v3_plugin_permissions';
  static const String _configKey = 'v3_plugin_configs';
  static const String _storageKey = 'v3_plugin_storage';
  static const String _accountsKey = 'v3_plugin_accounts';
  static const String _providerOwnersKey = 'v3_provider_owners';
  static const String _selectedGuestsKey = 'v3_selected_guests';

  /// 复用 v2 的通用宿主能力白名单；该实例不加载 v2 插件。
  final V2PluginService _hostCallDelegate = V2PluginService();

  V3PluginService() {
    // delegate 没有 v3 host，按其原有逻辑会拒绝所有权限请求。这里按 v3
    // 清单声明转授：插件声明过的权限键视为已授权；私网访问属于高危能力，
    // 必须由用户在宿主单独授权，默认拒绝。
    _hostCallDelegate.permissionRequester =
        (pluginId, key, reason) async => _permissionGranted(pluginId, key);
  }

  final Map<String, V3PluginHost> _hosts = {};
  final Map<String, String> _activationErrors = {};

  /// 激活期间的清单声明：`activate()` 返回后宿主才会写入 [_hosts]，但插件
  /// 在激活过程中就会通过 `ctx.http` / `ctx.permissions` 请求权限。此处先
  /// 用安装记录里的清单放行，避免把首次请求误判为拒绝并缓存。
  final Map<String, List<V2Permission>> _activationPermissions = {};

  /// 插件通过 `cerumusic.NoticeCenter('update', ...)` 上报更新时的回调。
  void Function(Map<String, dynamic> notice, PluginInfo plugin)? onUpdateNotice;
  final Map<String, StreamSubscription<Map<String, dynamic>>>
      _updateNoticeSubscriptions = {};
  final Map<String, Map<String, dynamic>> _configs = {};
  final Map<String, Map<String, dynamic>> _storage = {};

  /// pluginId -> accountId -> 登录表单值（卡密等），重启后用于恢复插件内存态。
  final Map<String, Map<String, Map<String, dynamic>>> _accounts = {};
  final Map<String, List<PluginPermissionState>> _permissions = {};
  final Map<String, bool> _enabled = {};
  final Map<String, PluginInfo> _installed = {};
  final PluginLocalServer _localServer = PluginLocalServer();
  final PluginWasmService _wasm = PluginWasmService();
  int _streamSeq = 0;

  /// 依赖持续 WASM 解密的插件在独立 Isolate 运行，避免播放时阻塞 UI。
  final Map<String, V3PluginIsolateClient> _isolateClients = {};

  /// 平台级实现选择：`sourceId -> pluginId`，与 v2 的设置页「平台实现」一致。
  final Map<String, String> _providerOwners = {};

  /// v3 兼容环境（洛雪兼容环境）导入的 Guest 运行时。
  ///
  /// Guest 是独立的 JS realm，只能响应 `musicUrl`；v3 的 `guest.lx` bootstrap
  /// 与 v2 兼容环境用的是同一套 realm 契约（expose/handle/ready/invokeHost），
  /// 因此可以直接复用 [GuestStore]。
  final Map<String, GuestStore> _guestStores = {};

  /// 兼容环境停用后仍保留已发现的 Guest 信息，让 UI 显示「关闭」而不是消失。
  final Map<String, List<GuestInfo>> _guestInfoCache = {};

  /// 每个兼容环境当前选中的 Guest。
  final Map<String, String> _selectedGuests = {};

  /// 在线导入洛雪音源脚本用的 HTTP 客户端。
  static final Dio _http = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 30),
      followRedirects: true,
      maxRedirects: 10,
    ),
  );

  bool _initialized = false;

  Map<String, V3PluginHost> get hosts => Map.unmodifiable(_hosts);
  Map<String, String> get activationErrors =>
      Map.unmodifiable(_activationErrors);

  /// 仅供测试：直接注入已激活宿主、Guest 信息与激活期权限声明，避免启动 JS 引擎。
  void initializeForTest({
    required Map<String, V3PluginHost> hosts,
    Map<String, List<GuestInfo>> guestInfos = const {},
    Map<String, List<V2Permission>> activationPermissions = const {},
  }) {
    _hosts
      ..clear()
      ..addAll(hosts);
    _guestInfoCache
      ..clear()
      ..addAll(guestInfos);
    _activationPermissions
      ..clear()
      ..addAll(activationPermissions);
  }

  final _uiEventController = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get uiEventStream => _uiEventController.stream;

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    final prefs = await SharedPreferences.getInstance();
    _decodeMap(prefs.getString(_stateKey)).forEach((key, value) {
      _enabled[key] = value == true;
    });
    _decodeMap(prefs.getString(_configKey)).forEach((key, value) {
      if (value is Map) {
        _configs[key] = Map<String, dynamic>.from(value);
      }
    });
    _decodeMap(prefs.getString(_storageKey)).forEach((key, value) {
      if (value is Map) {
        _storage[key] = Map<String, dynamic>.from(value);
      }
    });
    _decodeMap(prefs.getString(_accountsKey)).forEach((pluginId, value) {
      if (value is! Map) return;
      final byAccount = <String, Map<String, dynamic>>{};
      value.forEach((accountId, fields) {
        if (fields is Map) {
          byAccount[accountId.toString()] = Map<String, dynamic>.from(fields);
        }
      });
      _accounts[pluginId] = byAccount;
    });
    final permissionData = _decodeMap(prefs.getString(_permissionsKey));
    permissionData.forEach((key, value) {
      if (value is List) {
        _permissions[key] = value
            .whereType<Map>()
            .map(
              (e) =>
                  PluginPermissionState.fromJson(Map<String, dynamic>.from(e)),
            )
            .toList();
      }
    });
    _decodeMap(prefs.getString(_providerOwnersKey)).forEach((key, value) {
      if (value != null) _providerOwners[key] = value.toString();
    });
    _decodeMap(prefs.getString(_selectedGuestsKey)).forEach((key, value) {
      if (value != null) _selectedGuests[key] = value.toString();
    });

    final plugins = await loadPlugins();
    for (final plugin in plugins) {
      _installed[plugin.manifestId ?? plugin.id] = plugin;
      if (_enabled[plugin.manifestId ?? plugin.id] != false) {
        await _activate(plugin);
      }
    }
  }

  Future<List<PluginInfo>> loadPlugins() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    // 必须返回可变列表：安装/卸载流程会对它做 removeWhere，
    // 返回 const [] 会抛 "Cannot remove from an unmodified list"。
    if (raw == null) return <PluginInfo>[];
    final list = jsonDecode(raw) as List<dynamic>;
    return list
        .map((e) => PluginInfo.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<void> _savePlugins(List<PluginInfo> plugins) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode(plugins.map((p) => p.toJson()).toList()),
    );
  }

  Future<void> _saveState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_stateKey, jsonEncode(_enabled));
    await prefs.setString(_configKey, jsonEncode(_configs));
    await prefs.setString(_storageKey, jsonEncode(_storage));
    await prefs.setString(_accountsKey, jsonEncode(_accounts));
    await prefs.setString(
      _permissionsKey,
      jsonEncode(
        _permissions.map(
          (key, value) => MapEntry(key, value.map((e) => e.toJson()).toList()),
        ),
      ),
    );
    await prefs.setString(_providerOwnersKey, jsonEncode(_providerOwners));
    await prefs.setString(_selectedGuestsKey, jsonEncode(_selectedGuests));
  }

  /// 当前平台实际使用的 v3 插件（未选择时为 null，按安装顺序兜底）。
  String? providerOwner(String source) => _providerOwners[source];

  /// 用户选择某个平台的 v3 实现；传 null 恢复自动路由。
  Future<void> selectProviderOwner(String source, String? pluginId) async {
    if (pluginId == null) {
      _providerOwners.remove(source);
    } else {
      final host = _hosts[pluginId];
      if (host == null || !host.supportedSources.contains(source)) {
        throw StateError('该插件未提供平台 $source');
      }
      _providerOwners[source] = pluginId;
    }
    await _saveState();
  }

  /// 音质应该展示哪个插件声明：v3 兼容环境有选中的 Guest 时，用 Guest
  /// 上报的 `provider.qualities` 覆盖父清单，与 v2 兼容环境语义一致。
  ///
  /// 父清单写的是「环境可能支持的全部音质」（洛雪兼容环境 3.0.6 为
  /// 128k/320k/flac/flac24bit/hires/...），实际可用的只有当前洛雪音源
  /// `lx.send('inited', {sources})` 上报的那些。音质按钮、设置页和下载
  /// 弹窗都通过 [MusicSourceManager] 走这里，不能把父清单直接当能力列表。
  List<String> effectiveQualities(String pluginId, String sourceId) {
    final host = _hosts[pluginId];
    if (host == null) return const <String>[];

    if (host.manifest.toGuestAdapters().isNotEmpty) {
      final guests =
          _guestStores[pluginId]?.guests ?? _guestInfoCache[pluginId];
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

    return host.qualitiesFor(sourceId);
  }

  static Map<String, dynamic> _decodeMap(String? raw) {
    if (raw == null) return const {};
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
    } catch (_) {
      return const {};
    }
  }

  static String _sha256Short(String value) =>
      sha256.convert(utf8.encode(value)).toString().substring(0, 12);

  Future<String> _pluginsDir() async {
    final appDir = await getApplicationDocumentsDirectory();
    final dir = Directory('${appDir.path}/plugins');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir.path;
  }

  /// 安装 v3 插件；安装阶段只静态读取清单，不信任插件代码。
  Future<PluginInfo> install({
    required String code,
    String? fileName,
    String? sourceUrl,
  }) async {
    final artifact = V3ArtifactReader.readRequired(code);
    final pluginId = artifact.manifest.id;
    final dir = await _pluginsDir();
    final path = '$dir/v3-${_sha256Short(pluginId)}-plugin.js';
    await File(path).writeAsString(code);

    _configs[pluginId] = _configs[pluginId] ?? <String, dynamic>{};
    await _activate(
      PluginInfo(
        id: pluginId,
        name: artifact.manifest.name,
        version: artifact.manifest.version,
        author: artifact.manifest.author ?? '',
        description: artifact.manifest.description ?? '',
        installTime: DateTime.now(),
        filePath: path,
        format: PluginFormat.v3,
        manifestId: pluginId,
        supportedSources: artifact.manifest.toPluginSources(),
        permissions: artifact.manifest.toV2Permissions(),
        guestAdapters: artifact.manifest.toGuestAdapters(),
        guestPolicy: artifact.manifest.toGuestPolicy(),
        updateUrl: sourceUrl,
      ),
      code: code,
    );

    final plugins = List<PluginInfo>.of(await loadPlugins());
    final info = PluginInfo(
      id: pluginId,
      name: artifact.manifest.name,
      version: artifact.manifest.version,
      author: artifact.manifest.author ?? '',
      description: artifact.manifest.description ?? '',
      installTime: DateTime.now(),
      filePath: path,
      format: PluginFormat.v3,
      manifestId: pluginId,
      supportedSources: artifact.manifest.toPluginSources(),
      permissions: artifact.manifest.toV2Permissions(),
      guestAdapters: artifact.manifest.toGuestAdapters(),
      guestPolicy: artifact.manifest.toGuestPolicy(),
      updateUrl: sourceUrl,
    );
    plugins.removeWhere(
      (p) => (p.manifestId ?? p.id) == pluginId || p.id == pluginId,
    );
    plugins.add(info);
    _installed[pluginId] = info;
    _enabled[pluginId] = true;
    await _savePlugins(plugins);
    await _saveState();
    return info;
  }

  /// 含 WASM 资源并持续执行分片解密的插件才需要独立 Isolate；
  /// 普通音源插件留在主 isolate，避免额外开销。
  bool _requiresWasmIsolate(String code) =>
      code.contains('ctx.wasm.instantiate') ||
      code.contains('.wasm') && code.contains('readSample');

  Future<void> _startIsolateClient(String pluginId, String source) async {
    final client = V3PluginIsolateClient(
      pluginId: pluginId,
      hostCallDelegate: (method, data) =>
          handleHostCall(pluginId, method, data),
    );
    final accounts = _accountList(pluginId);
    try {
      await client.start(
        code: source,
        pluginId: pluginId,
        config: _configs[pluginId] ?? const {},
        accounts: accounts,
      );
      await _isolateClients[pluginId]?.stop();
      _isolateClients[pluginId] = client;
      print('[V3PluginService] isolate 运行时已启动: $pluginId');
    } catch (e) {
      print('[V3PluginService] isolate 运行时启动失败: $pluginId $e');
      await client.stop();
    }
  }

  void _bindUpdateNotice(
    String pluginId,
    PluginInfo plugin,
    V3PluginHost host,
  ) {
    _updateNoticeSubscriptions[pluginId]?.cancel();
    _updateNoticeSubscriptions[pluginId] = host.engine.pluginNoticeStream
        .where((notice) => notice['type'] == 'update')
        .listen((notice) => onUpdateNotice?.call(notice, plugin));
  }

  void _unbindUpdateNotice(String pluginId) {
    _updateNoticeSubscriptions.remove(pluginId)?.cancel();
  }

  Future<void> _activate(PluginInfo info, {String? code}) async {
    final pluginId = info.manifestId ?? info.id;
    final path = info.filePath;
    if (path == null || !await File(path).exists()) {
      _activationErrors[pluginId] = '插件文件不存在';
      return;
    }
    try {
      final source = code ?? await File(path).readAsString();
      var declared = info.permissions;
      if (declared.isEmpty) {
        try {
          declared = V3ArtifactReader.readRequired(
            source,
          ).manifest.toV2Permissions();
        } catch (_) {
          // 清单读取失败时保留空声明；宿主激活后仍以运行时清单为准。
        }
      }
      // activate() 内的 HTTP / permissions 调用发生在 _hosts 赋值之前，
      // 这里先放行清单声明过的权限，避免首次请求被误拒并写入缓存。
      _activationPermissions[pluginId] = declared;
      _localServer.closePlugin(pluginId);
      _hosts[pluginId]?.dispose();
      final host = await V3PluginHost.load(
        code: source,
        pluginId: pluginId,
        config: _configs[pluginId],
        onHostCall: (method, data) => handleHostCall(pluginId, method, data),
      );
      host.engine.setSyncWasmHandler(_handleSyncWasm);
      _hosts[pluginId] = host;
      _activationPermissions.remove(pluginId);
      _bindUpdateNotice(pluginId, info, host);
      _activationErrors.remove(pluginId);

      // 修复旧版本安装记录：当时 install() 没把 v3 清单的 guestAdapters /
      // guestPolicy 写进 PluginInfo，插件管理页因此识别不出兼容环境，
      // 「添加插件」下拉也就没有「洛雪格式」。激活成功时按权威清单回写。
      final adapters = host.manifest.toGuestAdapters();
      if (adapters.isNotEmpty) {
        final stored = _installed[pluginId];
        if (stored == null || stored.guestAdapters.isEmpty) {
          final updated = (stored ?? info).copyWith(
            guestAdapters: adapters,
            guestPolicy: host.manifest.toGuestPolicy(),
          );
          _installed[pluginId] = updated;
          final plugins = List<PluginInfo>.of(await loadPlugins());
          final index = plugins.indexWhere(
            (p) => (p.manifestId ?? p.id) == pluginId || p.id == pluginId,
          );
          if (index >= 0) {
            plugins[index] = updated;
          } else {
            plugins.add(updated);
          }
          await _savePlugins(plugins);
        }
      }
      // 插件把凭据放在内存变量里，重启后需重新调用 login 注入。
      for (final entry in (_accounts[pluginId] ?? const {}).entries) {
        try {
          await host.loginAccount(entry.key, entry.value);
        } catch (e) {
          print(
            '[V3PluginService] 恢复账号失败 plugin=$pluginId '
            'account=${entry.key}: $e',
          );
        }
      }

      // 依赖 WASM 的插件（Apple Music 的 DRM 解密 + ALAC 软解码）在播放时
      // 会持续执行音频分片生成；放到独立 Isolate，与 CeruMusic worker 对齐。
      if (_requiresWasmIsolate(source)) {
        await _startIsolateClient(pluginId, source);
      }

      // 兼容环境：导出 bootstrap 模块并初始化 GuestStore。
      await _setupGuestStores(pluginId, host);
    } catch (e) {
      _activationPermissions.remove(pluginId);
      _activationErrors[pluginId] = e.toString();
    }
  }

  // ---- Guest（洛雪子插件）-------------------------------------------------

  /// v3 兼容环境：把制品里的 Guest bootstrap 模块导出成文件并初始化 GuestStore。
  ///
  /// v3 制品把 bootstrap 作为附加模块打进同一个 bundle
  /// （`exports.modules = { "guest.lx": GuestLxModule }`），
  /// 与 CeruMusic `artifact.modules[adapter.bootstrap]` 的语义一致。
  Future<void> _setupGuestStores(String pluginId, V3PluginHost host) async {
    final adapters = host.manifest.toGuestAdapters();
    if (adapters.isEmpty) return;
    _guestStores.remove(pluginId)?.dispose();
    final dir = await _pluginsDir();
    for (final adapter in adapters) {
      final bootstrap = await host.extractBootstrapModule(adapter.bootstrap);
      if (bootstrap == null || bootstrap.isEmpty) {
        print(
          '[V3PluginService] 未找到 bootstrap 模块 ${adapter.bootstrap} '
          'plugin=$pluginId',
        );
        continue;
      }
      final fileName = 'v3-$pluginId-${adapter.id}.bootstrap.js';
      // 统一挂到固定槽位，Guest realm 不依赖 bootstrap 函数的全局名
      // （v3 制品里是 `const GuestLxModule = ...`，属于词法绑定）。
      await File(
        '$dir/$fileName',
      ).writeAsString('globalThis.__mintGuestBootstrap = $bootstrap;');
      final store = GuestStore(
        pluginId: pluginId,
        adapter: adapter,
        bootstrapFileName: fileName,
        onGuestHostCall: (method, data) =>
            _handleGuestHostCall(pluginId, method, data),
      );
      GuestStore.getAppDocs = getApplicationDocumentsDirectory;
      await store.initialize();
      _guestInfoCache[pluginId] = List<GuestInfo>.from(store.guests);
      final saved = _selectedGuests[pluginId];
      if (saved != null) await store.select(saved);
      _guestStores[pluginId] = store;
      print(
        '[V3PluginService] 兼容环境 $pluginId 适配器 ${adapter.id} '
        '已就绪，guests=${store.guests.length}',
      );
    }
    // GuestStore 在插件 activate 之后才建立，插件内部的 `enabledSources`
    // 仍是激活时的空集合；这里补一次 predicate 调用让兼容环境重新同步，
    // 否则聚合（`mix`）音源的 fanOut 目标恒为 0，搜索始终无结果。
    if (_guestStores.containsKey(pluginId)) {
      await refreshProviderVisibility(pluginId);
    }
  }

  /// 让兼容环境重新同步它内部缓存的「可见音源 / 聚合目标」。
  ///
  /// 洛雪兼容环境把「当前选中的 LX 音源支持哪些平台」缓存在 `enabledSources`
  /// 里，只在 `when.predicate`（`lx.provider.visibility`）被调用时才重新读取
  /// `ctx.guests.list()`；聚合音源（`providers[].id = "mix"`）的 fanOut 目标
  /// 正是它。CeruMusic 渲染音源列表时会逐个评估 predicate，MintMusic 没有
  /// 这一步，因此必须在 Guest 就绪/变更后主动调用一次。
  Future<void> refreshProviderVisibility(String pluginId) async {
    final host = _hosts[pluginId];
    if (host == null) return;
    final invoked = <String>{};
    for (final decl in host.manifest.providerDecls) {
      final when = decl['when'];
      if (when is! Map) continue;
      final predicate = when['predicate']?.toString();
      if (predicate == null || predicate.isEmpty) continue;
      // 同一个 predicate 只需触发一次同步，重复调用只会白跑 JS。
      if (!invoked.add(predicate) || !host.actions.contains(predicate)) {
        continue;
      }
      try {
        await host.invokeAction(predicate, {
          'providerId': decl['id']?.toString() ?? '',
        });
      } catch (e) {
        print(
          '[V3PluginService] 刷新 Provider 可见性失败 '
          'plugin=$pluginId predicate=$predicate: $e',
        );
      }
    }
  }

  /// Guest 变更可能发生在插件的 host call 栈里（`guests.select`），
  /// 此时直接重入 QuickJS 会破坏正在执行的 JS 上下文，延到下一个事件循环。
  void _scheduleVisibilityRefresh(String pluginId) {
    unawaited(
      Future<void>.delayed(Duration.zero).then((_) async {
        try {
          await refreshProviderVisibility(pluginId);
        } catch (e) {
          print(
            '[V3PluginService] 异步刷新 Provider 可见性失败 '
            'plugin=$pluginId: $e',
          );
        }
      }),
    );
  }

  /// Guest realm 的宿主能力（http.request / http.cancel / notify）。
  Future<Object?> _handleGuestHostCall(
    String pluginId,
    String method,
    Map<String, dynamic> data,
  ) async {
    if (method == 'http.request') {
      // Guest 的网络请求复用 v2 的通用 HTTP 通道（权限按 Guest 策略放行的
      // network.request / network.private）。
      return _hostCallDelegate.handleHostCall(pluginId, 'http.request', data);
    }
    if (method == 'http.cancel') return {'ok': true};
    if (method == 'notify') {
      _uiEventController.add({
        'type': 'notify',
        'pluginId': pluginId,
        'data': data,
      });
      return {'ok': true};
    }
    return {
      'error': {'code': 'UNSUPPORTED', 'message': 'Guest 不支持: $method'},
    };
  }

  /// 调用 Guest 的 musicUrl（对齐 CeruMusic 的 `guests.invoke`）。
  Future<Object?> _invokeGuest(
    String pluginId,
    Map<String, dynamic> data,
  ) async {
    final store = _guestStores[pluginId];
    if (store == null) {
      return {
        'error': {'code': 'NO_COMPAT', 'message': '未安装兼容环境'},
      };
    }
    final guestId = data['guestId']?.toString();
    final runtime =
        guestId == null ? store.selectedRuntime : store.runtimeFor(guestId);
    if (runtime == null) {
      return {
        'error': {'code': 'NO_GUEST', 'message': '请先导入并选择一个洛雪音源'},
      };
    }
    if (data['method']?.toString() != 'musicUrl') {
      return {
        'error': {'code': 'UNSUPPORTED', 'message': 'Guest 只提供 musicUrl'},
      };
    }
    final input = data['input'] is Map
        ? Map<String, dynamic>.from(data['input'])
        : <String, dynamic>{};
    final musicInfo = input['musicInfo'] is Map
        ? Map<String, dynamic>.from(input['musicInfo'])
        : <String, dynamic>{};
    try {
      final url = await runtime.invokeMusicUrl(
        source: input['source']?.toString() ?? '',
        quality: input['quality']?.toString() ?? '',
        musicInfo: musicInfo,
      );
      if (url == null || !url.startsWith(RegExp(r'https?://'))) {
        return {
          'error': {'code': 'BAD_URL', 'message': '洛雪音源未返回有效播放地址'},
        };
      }
      return url;
    } catch (e) {
      print('[V3PluginService] guests.invoke 异常: $e');
      return {
        'error': {'code': 'GUEST_ERROR', 'message': e.toString()},
      };
    }
  }

  /// 插件主动请求导入洛雪音源：由宿主弹出系统文件选择器。
  ///
  /// 与 CeruMusic 一致：兼容环境插件需声明 `guests.manage` 权限；
  /// 用户取消选择时返回 null（插件据此保持原状态，不报错）。
  Future<Object?> _importGuestWithPicker(String pluginId) async {
    if (_guestStores[pluginId] == null) {
      return {
        'error': {'code': 'NO_COMPAT', 'message': '未安装兼容环境'},
      };
    }
    if (!_permissionGranted(pluginId, 'guest.manage') &&
        !_permissionGranted(pluginId, 'guests.manage')) {
      return {
        'error': {'code': 'PERMISSION_DENIED', 'message': '未声明子插件管理权限'},
      };
    }
    try {
      final picked = await FilePicker.platform.pickFiles(
        dialogTitle: '导入洛雪音源',
        type: FileType.custom,
        allowedExtensions: ['js'],
      );
      if (picked == null || picked.files.isEmpty) return null;
      final path = picked.files.single.path;
      if (path == null || path.isEmpty) {
        return {
          'error': {'code': 'NO_FILE', 'message': '无法读取所选文件'},
        };
      }
      final code = await File(path).readAsString();
      final guest = await importGuestScript(pluginId, '', code);
      return guest.toJson();
    } catch (e) {
      print('[V3PluginService] guests.import 失败: $e');
      return {
        'error': {'code': 'IMPORT_FAILED', 'message': e.toString()},
      };
    }
  }

  /// 兼容环境导入的 Guest 列表（供插件 `ctx.guests.list()` 与设置页使用）。
  List<GuestInfo> listGuests(String pluginId) {
    final store = _guestStores[pluginId];
    if (store != null) return store.guests;
    return _guestInfoCache[pluginId] ?? const [];
  }

  /// Guest 动态上报的 Provider（洛雪音源支持的平台与音质）。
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

  /// 导入一段 LX 脚本作为 Guest（对应桌面端「添加插件 → 洛雪格式」）。
  Future<GuestInfo> importGuestScript(
    String pluginId,
    String adapterId,
    String code,
  ) async {
    final store = _guestStores[pluginId];
    if (store == null) throw Exception('兼容环境未安装或未启用');
    final guest = await store.importScript(code);
    _guestInfoCache[pluginId] = List<GuestInfo>.from(store.guests);
    final selected = store.selectedId;
    if (selected != null) {
      _selectedGuests[pluginId] = selected;
      await _saveState();
    }
    _notifyEntriesInvalidated(pluginId);
    _scheduleVisibilityRefresh(pluginId);
    return guest;
  }

  /// 从 URL 下载并导入一段 LX 脚本作为 Guest。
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

  Future<void> selectGuest(String pluginId, String? guestId) async {
    await _guestStores[pluginId]?.select(guestId);
    if (guestId == null) {
      _selectedGuests.remove(pluginId);
    } else {
      _selectedGuests[pluginId] = guestId;
    }
    await _saveState();
    _notifyEntriesInvalidated(pluginId);
    _scheduleVisibilityRefresh(pluginId);
  }

  Future<void> removeGuest(String pluginId, String guestId) async {
    final store = _guestStores[pluginId];
    if (store != null) {
      await store.remove(guestId);
      _guestInfoCache[pluginId] = List<GuestInfo>.from(store.guests);
    } else {
      // 兼容环境停用时 Guest 运行时已销毁，只剩缓存列表；此时仍要删除
      // 磁盘上的脚本，否则重新启用兼容环境后该音源会再次出现。
      _guestInfoCache[pluginId] =
          (_guestInfoCache[pluginId] ?? const <GuestInfo>[])
              .where((g) => g.id != guestId)
              .toList();
      await GuestStore.deleteStoredScript(pluginId, guestId);
    }
    if (_selectedGuests[pluginId] == guestId) {
      _selectedGuests.remove(pluginId);
    }
    await _saveState();
    _notifyEntriesInvalidated(pluginId);
    _scheduleVisibilityRefresh(pluginId);
  }

  /// Guest 变化会改变音质能力，通知订阅者刷新可用音质与音源列表。
  void _notifyEntriesInvalidated(String pluginId) {
    _uiEventController.add({
      'type': 'entriesInvalidated',
      'pluginId': pluginId,
      'data': <String, dynamic>{},
    });
  }

  // ---- UI 贡献点 -----------------------------------------------------------

  /// Flutter 侧注册的歌单导入弹窗处理器。
  ///
  /// `ui.playlistImport.open` 必须由界面参与（选平台、粘贴链接、写入歌单）。
  /// 与 v2 UI 桥一致：先回执 host call、再在后台打开弹窗，避免插件 action
  /// 尚未返回时宿主又重入 JS 引擎造成互相等待。
  void Function(String pluginId, Map<String, dynamic> data)?
      playlistImportRequestHandler;

  /// 已启用 v3 插件声明的 `slot: playlist.import` 菜单项。
  List<V2PlaylistImportMenu> get playlistImportMenus {
    final result = <V2PlaylistImportMenu>[];
    for (final entry in _hosts.entries) {
      final pluginId = entry.key;
      final manifest = entry.value.manifest;
      if (_enabled[pluginId] == false) continue;
      for (final menu in manifest.menuDecls) {
        final id = menu['id']?.toString() ?? '';
        if (id.isEmpty || menu['slot']?.toString() != 'playlist.import') {
          continue;
        }
        final when = menu['when'];
        final kinds = when is Map ? when['kinds'] : null;
        if (kinds is List &&
            kinds.isNotEmpty &&
            !kinds.contains('playlist')) {
          continue;
        }
        final commandId = menu['commandId']?.toString() ?? '';
        if (commandId.isEmpty) continue;
        final title = menu['title']?.toString() ?? '';
        result.add(
          V2PlaylistImportMenu(
            pluginId: pluginId,
            pluginName: manifest.name,
            id: id,
            title: title.isNotEmpty ? title : manifest.name,
            description: menu['description']?.toString(),
            commandId: commandId,
            icon: menu['icon'] is Map
                ? Map<String, dynamic>.from(menu['icon'] as Map)
                : null,
          ),
        );
      }
    }
    return result;
  }

  /// 插件声明的歌单导入来源（`provides.importers`）。
  List<V2PlaylistImporter> playlistImportersFor(String pluginId) {
    final host = _hosts[pluginId];
    if (host == null || _enabled[pluginId] == false) return const [];
    return host.manifest.importerDecls
        .map(V2PlaylistImporter.fromJson)
        .where((importer) => importer.id.isNotEmpty)
        .toList();
  }

  /// 打开插件导入入口：v3 的 `ui.menus[].commandId` 直接指向 action id。
  Future<Map<String, dynamic>> invokePlaylistImportMenu(
    String pluginId,
    String menuId,
  ) async {
    final host = _hosts[pluginId];
    if (host == null || _enabled[pluginId] == false) {
      throw StateError('插件已停用或卸载，无法导入');
    }
    final menu = host.manifest.menuDecls
        .where(
          (m) =>
              m['id']?.toString() == menuId &&
              m['slot']?.toString() == 'playlist.import',
        )
        .firstOrNull;
    if (menu == null) throw StateError('插件未提供该导入入口');
    final action = menu['commandId']?.toString() ?? '';
    if (action.isEmpty || !host.actions.contains(action)) {
      throw StateError('插件未注册导入动作 $action');
    }
    final raw = await host.invokeAction(action, const <String, dynamic>{});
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
    if (host == null) throw StateError('插件尚未激活');
    return host.invokePlaylistImporter(importerId, input);
  }

  Future<void> setEnabled(String pluginId, bool enabled) async {
    _enabled[pluginId] = enabled;
    if (!enabled) {
      unawaited(_isolateClients.remove(pluginId)?.stop());
      _localServer.closePlugin(pluginId);
      _unbindUpdateNotice(pluginId);
      _hosts.remove(pluginId)?.dispose();
      // 停用兼容环境时销毁 Guest 运行时，但保留音源信息，
      // UI 才能以“已停用”状态继续显示已导入的洛雪音源（与 v2 一致）。
      final store = _guestStores.remove(pluginId);
      if (store != null) {
        _guestInfoCache[pluginId] = List<GuestInfo>.from(store.guests);
        store.dispose();
      }
    } else {
      final info = _installed[pluginId];
      if (info != null) await _activate(info);
    }
    // 同步 PluginInfo 的启用态，否则插件管理页的开关状态不会刷新。
    final info = _installed[pluginId];
    if (info != null) {
      final updated = info.copyWith(isEnabled: enabled);
      _installed[pluginId] = updated;
      final plugins = List<PluginInfo>.of(await loadPlugins());
      plugins.removeWhere(
        (p) => (p.manifestId ?? p.id) == pluginId || p.id == pluginId,
      );
      plugins.add(updated);
      await _savePlugins(plugins);
    }
    await _saveState();
  }

  Future<void> uninstall(String pluginId) async {
    await _isolateClients.remove(pluginId)?.stop();
    _localServer.closePlugin(pluginId);
    _unbindUpdateNotice(pluginId);
    _hosts.remove(pluginId)?.dispose();
    _guestStores.remove(pluginId)?.dispose();
    _guestInfoCache.remove(pluginId);
    _selectedGuests.remove(pluginId);
    await _deleteGuestBootstraps(pluginId);
    _activationErrors.remove(pluginId);
    _enabled.remove(pluginId);
    _configs.remove(pluginId);
    _storage.remove(pluginId);
    _accounts.remove(pluginId);
    _permissions.remove(pluginId);
    _installed.remove(pluginId);
    final plugins = List<PluginInfo>.of(await loadPlugins());
    plugins.removeWhere(
      (p) => (p.manifestId ?? p.id) == pluginId || p.id == pluginId,
    );
    await _savePlugins(plugins);
    await _saveState();
  }

  /// 删除某个 v3 插件导出的 Guest bootstrap 文件（`v3-<pluginId>-*.bootstrap.js`）。
  Future<void> _deleteGuestBootstraps(String pluginId) async {
    try {
      final dir = Directory(await _pluginsDir());
      final prefix = 'v3-$pluginId-';
      final files = dir.listSync().whereType<File>().where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith(prefix) && name.endsWith('.bootstrap.js');
      }).toList();
      for (final file in files) {
        await file.delete();
      }
    } catch (e) {
      print('[V3PluginService] 清理 Guest bootstrap 失败 plugin=$pluginId: $e');
    }
  }

  V3PluginHost? getV3Provider(String sourceId, {String? method}) {
    final host = _hosts.entries
        .where((entry) => entry.value.supportedSources.contains(sourceId))
        .firstOrNull
        ?.value;
    if (host == null) return null;
    if (method != null && !host.supportsProvider(sourceId, method)) return null;
    return host;
  }

  Iterable<V3PluginHost> hostsFor(String sourceId) =>
      _hosts.values.where((host) => host.supportedSources.contains(sourceId));

  /// 供 MusicSourceManager 使用的统一能力清单。
  List<Map<String, String>> get providerDescriptors {
    final out = <Map<String, String>>[];
    _hosts.forEach((pluginId, host) {
      host.providerMethods.forEach((providerId, methods) {
        for (final method in methods) {
          out.add({
            'pluginId': pluginId,
            'providerId': providerId,
            'method': method,
          });
        }
      });
    });
    return out;
  }

  /// 跨 Isolate 传递 provider 参数。
  ///
  /// `tracks.resolve` 的第一个参数是 ResourceRef Map（含 data/request 等嵌套
  /// 结构）。旧实现用 `e.toString()` 会把 Map 变成字符串，插件里 `ref.id`
  /// 变成 undefined，最终 `/api/music/url` 返回 500。SendPort 支持结构化
  /// 数据，这里只做一次 JSON 归一化，保证参数既安全又保持原结构。
  List<Object?>? _isolateSafeArgs(List<Object?> args) {
    try {
      final decoded = jsonDecode(jsonEncode(args));
      return decoded is List ? List<Object?>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  /// 按 pluginId 精确路由 provider 调用；WASM 插件的 resolve 在 Isolate 执行。
  Future<String?> invokeProviderForPlugin(
    String pluginId,
    String providerId,
    String method,
    List<Object?> args,
  ) async {
    final host = _hosts[pluginId];
    if (host == null || !host.supportsProvider(providerId, method)) return null;
    final client = _isolateClients[pluginId];
    final isolateArgs = _isolateSafeArgs(args);
    if (method == 'tracks.resolve' &&
        isolateArgs != null &&
        client != null &&
        client.isRunning) {
      try {
        return await client.invokeProvider(
          provider: providerId,
          method: method,
          args: isolateArgs,
        );
      } catch (e) {
        print('[V3PluginService] isolate resolve 失败，回退主 isolate: $e');
      }
    }
    return host.invokeProvider(providerId, method, args);
  }

  Future<String?> invokeProvider(
    String providerId,
    String method,
    List<Object?> args,
  ) async {
    // 音频 URL 解析会触发插件的 server.serve + 持续 WASM 分片生成。
    // 迁移到独立 Isolate 后，UI 线程不再参与解码，播放不再掉帧。
    if (method == 'tracks.resolve') {
      final isolateArgs = _isolateSafeArgs(args);
      if (isolateArgs != null) {
        for (final entry in _isolateClients.entries) {
          final host = _hosts[entry.key];
          if (host != null && host.supportsProvider(providerId, method)) {
            try {
              return await entry.value.invokeProvider(
                provider: providerId,
                method: method,
                args: isolateArgs,
              );
            } catch (e) {
              print('[V3PluginService] isolate resolve 失败，回退主 isolate: $e');
              return host.invokeProvider(providerId, method, args);
            }
          }
        }
      }
    }
    for (final host in _hosts.values) {
      if (host.supportsProvider(providerId, method)) {
        return host.invokeProvider(providerId, method, args);
      }
    }
    return null;
  }

  Future<String?> invokeAction(
    String pluginId,
    String actionId,
    Map<String, dynamic> input,
  ) async {
    final host = _hosts[pluginId];
    if (host == null) return null;
    return host.invokeAction(actionId, input);
  }

  List<PluginPermissionState> permissionsFor(String pluginId) =>
      List.unmodifiable(_permissions[pluginId] ?? const []);

  Map<String, dynamic>? getConfigSchema(String pluginId) {
    final info = _installed[pluginId];
    if (info == null) return null;
    final raw = _hosts[pluginId]?.manifest.raw ?? const <String, dynamic>{};
    final config = raw['config'];
    return config is Map ? Map<String, dynamic>.from(config) : null;
  }

  /// 读取 v3 `kind: web` 视图的入口函数源码，交给 WebView 承载。
  /// `component` / `native` 视图不在此列，插件会在能力探测中看到 available=false。
  Future<Map<String, dynamic>?> loadWebSurface(String pluginId) async {
    final host = _hosts[pluginId];
    if (host == null) return null;
    final views = host.manifest.viewDecls
        .where((view) => view['kind']?.toString() == 'web')
        .toList();
    if (views.isEmpty) return null;
    final view = views.first;
    final viewId = view['id']?.toString() ?? '';
    final module = view['module']?.toString() ?? '';
    final title = view['title']?.toString() ?? host.manifest.name;

    final expr = '''
(function () {
  var roots = [];
  if (typeof exports !== 'undefined') {
    ['views', 'surfaces', 'entries', 'modules'].forEach(function (key) {
      if (exports[key]) roots.push(exports[key]);
    });
  }
  var names = [${jsonEncode(module)}, ${jsonEncode(viewId)}];
  for (var i = 0; i < roots.length; i++) {
    for (var j = 0; j < names.length; j++) {
      var value = roots[i][names[j]];
      if (typeof value === 'function') return value.toString();
    }
  }
  return null;
})()
''';
    final source = await host.engine.callPluginMethod(expr);
    if (source == null || source.isEmpty || source == 'null') return null;
    return {
      'title': title,
      'source': source,
      'presentation': <String, dynamic>{},
      'state': <String, dynamic>{},
    };
  }

  /// 插件在 `provides.accounts` 声明的登录入口（如「Apple Music 卡密」）。
  List<Map<String, dynamic>> accountDecls(String pluginId) =>
      _hosts[pluginId]?.manifest.accountDecls ?? const [];

  Map<String, dynamic> accountValues(String pluginId, String accountId) =>
      Map<String, dynamic>.unmodifiable(
        _accounts[pluginId]?[accountId] ?? const {},
      );

  bool isAccountLoggedIn(String pluginId, String accountId) =>
      (_accounts[pluginId]?[accountId] ?? const {}).isNotEmpty;

  /// 调用插件注册的账号 login 实现，成功后再持久化表单值。
  Future<void> loginAccount(
    String pluginId,
    String accountId,
    Map<String, dynamic> values,
  ) async {
    final host = _hosts[pluginId];
    if (host == null) throw StateError('插件尚未激活: $pluginId');
    final raw = await host.loginAccount(accountId, values);
    if (raw == null || raw.isEmpty || raw == 'null') return;
    dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      decoded = raw;
    }
    if (decoded is Map && decoded['error'] != null) {
      throw Exception(decoded['error'].toString());
    }
    (_accounts[pluginId] ??= <String, Map<String, dynamic>>{})[accountId] =
        Map<String, dynamic>.from(values);
    await _saveState();
    // 卡密变更必须同步到后台 isolate，否则其中的 activeCard 为空，
    // /api/music/url 会返回 500（服务端返回 500）。
    final client = _isolateClients[pluginId];
    if (client != null) {
      await client.syncAccounts(_accountList(pluginId));
    }
  }

  List<Map<String, dynamic>> _accountList(
    String pluginId,
  ) =>
      (_accounts[pluginId] ?? const {})
          .entries
          .map((entry) =>
              <String, dynamic>{'id': entry.key, 'values': entry.value})
          .toList();

  Future<void> logoutAccount(String pluginId, String accountId) async {
    _accounts[pluginId]?.remove(accountId);
    await _saveState();
  }

  Map<String, dynamic> getConfig(String pluginId) =>
      Map.unmodifiable(_configs[pluginId] ?? const {});

  Future<void> setConfig(String pluginId, Map<String, dynamic> config) async {
    _configs[pluginId] = Map<String, dynamic>.from(config);
    await _saveState();
    final info = _installed[pluginId];
    if (info != null && _enabled[pluginId] != false) await _activate(info);
  }

  // ---- 本地音频服务的「拉取式」流式接口 ----

  /// 把一次播放器请求交给插件 handler：此时只返回状态码与响应头，
  /// 音频体留给 [PluginLocalServer] 按播放器读取节奏分片拉取。
  Future<Map<String, dynamic>> _serveV3Request(
    String pluginId,
    String serverId,
    Map<String, dynamic> request,
  ) async {
    final host = _hosts[pluginId];
    final token = 'stream-$pluginId:$serverId-${_streamSeq++}';
    if (host == null) {
      return <String, dynamic>{'status': 500, 'headers': const {}, 'body': ''};
    }
    final raw = await host.engine.callPluginMethod(
      '__mintV3ServerHandle(${jsonEncode(serverId)}, '
      '${jsonEncode(jsonEncode(request))}, ${jsonEncode(token)})',
      timeout: const Duration(seconds: 120),
    );
    final result = PluginLocalServer.decodeResult(raw);
    if (result['stream'] == true) result['streamToken'] = token;
    return result;
  }

  Future<String?> _pullV3ServerChunk(String pluginId, String token) async {
    final host = _hosts[pluginId];
    if (host == null) return null;
    final raw = await host.engine.callPluginMethod(
      '__mintV3ServerRead(${jsonEncode(token)})',
      timeout: const Duration(seconds: 120),
    );
    return PluginLocalServer.decodeChunk(raw);
  }

  void _abortV3ServerStream(String pluginId, String token) {
    try {
      _hosts[pluginId]?.engine.evaluate(
            '__mintV3ServerAbort(${jsonEncode(token)}); true',
          );
    } catch (_) {}
  }

  /// 处理 JS 侧同步 WASM 导出函数调用。
  String _handleSyncWasm(String json) {
    try {
      final data = jsonDecode(json) as Map<String, dynamic>;
      final action = data['action']?.toString() ?? '';
      final id = data['id']?.toString() ?? '';
      switch (action) {
        case 'createInstance':
          return jsonEncode(
            _wasm.createInstanceFromModule(data['moduleId']?.toString() ?? ''),
          );
        case 'call':
          final args = (data['args'] as List?)?.cast<Object?>() ?? const [];
          return jsonEncode(
            _wasm.call(id, data['name']?.toString() ?? '', args),
          );
        case 'readRanges':
          return jsonEncode(
            _wasm.readRanges(
              id,
              (data['ranges'] as List?) ?? const <dynamic>[],
            ),
          );
        case 'readMemory':
          return jsonEncode(_wasm.readMemory(id));
        case 'writeMemory':
          _wasm.writeMemory(id, data['data']?.toString() ?? '');
          return '{"ok":true}';
        case 'writeMemoryRanges':
          _wasm.writeMemoryRanges(
            id,
            (data['ranges'] as List?) ?? const <dynamic>[],
          );
          return '{"ok":true}';
        case 'growMemory':
          final pages = (data['pages'] as num?)?.toInt() ?? 0;
          return jsonEncode(_wasm.growMemory(id, pages));
        default:
          return jsonEncode(<String, dynamic>{'error': '未知 WASM 操作: $action'});
      }
    } catch (e) {
      return jsonEncode(<String, dynamic>{'error': e.toString()});
    }
  }

  Future<Object?> handleHostCall(
    String pluginId,
    String method,
    Map<String, dynamic> data,
  ) async {
    switch (method) {
      case 'wasm.instantiate':
        final name = data['name']?.toString() ?? '';
        final host = _hosts[pluginId];
        if (host == null) {
          return {
            'error': {'code': 'PLUGIN_NOT_ACTIVE', 'message': '插件尚未激活'},
          };
        }
        if (name.isEmpty) {
          return {
            'error': {'code': 'INVALID_NAME', 'message': 'WASM 资源名为空'},
          };
        }
        return _wasm.instantiate(host.artifact.code, name);
      case 'server.serve':
        final serverId = data['id']?.toString() ?? '';
        if (serverId.isEmpty) {
          return {
            'error': {'code': 'INVALID_ID', 'message': '服务 ID 为空'},
          };
        }
        final serverKey = '$pluginId:$serverId';
        final server = await _localServer.serve(
          serverKey,
          (request) => _serveV3Request(pluginId, serverId, request),
          pullChunk: (token) => _pullV3ServerChunk(pluginId, token),
          abortStream: (token) => _abortV3ServerStream(pluginId, token),
        );
        print(
          '[V3PluginService] server.serve: plugin=$pluginId '
          'id=$serverId url=${server['url']}',
        );
        return server;
      case 'server.close':
        final id = data['id']?.toString() ?? '';
        if (id.isNotEmpty) _localServer.close('$pluginId:$id');
        return {'ok': true};
      case 'storage.get':
        return (_storage[pluginId] ?? const {})[data['key']?.toString()];
      case 'storage.set':
        final key = data['key']?.toString();
        if (key == null || key.isEmpty) return {'ok': false};
        (_storage[pluginId] ??= <String, dynamic>{})[key] = data['value'];
        await _saveState();
        return {'ok': true};
      case 'storage.delete':
        (_storage[pluginId] ??= <String, dynamic>{}).remove(
          data['key']?.toString(),
        );
        await _saveState();
        return {'ok': true};
      case 'config.set':
        final key = data['key']?.toString();
        if (key == null || key.isEmpty) return {'ok': false};
        final next = Map<String, dynamic>.of(_configs[pluginId] ?? const {});
        next[key] = data['value'];
        await setConfig(pluginId, next);
        return {'ok': true};
      case 'entries.invalidate':
        // 插件重新注册 Provider 后通知宿主刷新可见性/路由。
        // 洛雪兼容环境切换洛雪音源后会重新 ctx.providers.register 并调用
        // entries.invalidate()，宿主必须回填注册表，否则新注册的 Provider
        // 不会出现在音源列表里。
        await _invalidateEntries(pluginId);
        return {'ok': true};
      case 'entries.selection':
        return _currentSelection();
      case 'permissions.query':
      case 'permissions.request':
        return {
          'status': _permissionGranted(pluginId, data['key']?.toString() ?? '')
              ? 'granted'
              : 'denied',
        };
      case 'permissions.getGranted':
        return _grantedPermissions(pluginId);
      case 'permissions.requestGroup':
        return {
          'status': _permissionGranted(pluginId, data['key']?.toString() ?? '')
              ? 'granted'
              : 'denied',
          'grants': _grantedPermissions(pluginId),
        };
      case 'music.sources':
        return _musicSources();
      case 'guests.list':
        // ctx.guests.list() 的 v3 协议返回裸数组（GuestInfo[]），
        // 包成对象会让兼容环境的 guests.find(...) 直接失败。
        return listGuests(pluginId).map((g) => g.toJson()).toList();
      case 'guests.import':
        // 对齐 CeruMusic 的 `DesktopPluginHost.importGuest`：插件主动请求导入
        // 洛雪音源时由宿主弹出文件选择器。
        return _importGuestWithPicker(pluginId);
      case 'guests.select':
        await selectGuest(pluginId, data['guestId']?.toString());
        return {'ok': true};
      case 'guests.remove':
        await removeGuest(pluginId, data['guestId']?.toString() ?? '');
        return {'ok': true};
      case 'guests.invoke':
        return _invokeGuest(pluginId, data);
      case 'guest.runGuest':
        return {
          'error': {'code': 'UNSUPPORTED', 'message': '宿主尚未接入 runGuest'},
        };
      case 'ui.notify':
        _uiEventController.add({
          'type': 'notify',
          'pluginId': pluginId,
          'data': data,
        });
        return {'ok': true};
      case 'ui.playlistImport.open':
        // 回执后由 Flutter 侧打开导入弹窗；不能 await 用户操作，
        // 否则调用的插件 action 会一直挂起。
        playlistImportRequestHandler?.call(pluginId, data);
        return {'ok': true};
      case 'capabilities.get':
        return _capability(data['name']?.toString() ?? '');
      case 'capabilities.list':
        return {
          'app': _capability('app'),
          'http': _capability('http'),
          'storage': _capability('storage'),
          'player': _capability('player'),
          'library': _capability('library'),
        };
      case 'app.getInfo':
        return {
          'name': 'MintMusic',
          'runtime': 'ceru-v3-compatible',
          'supportedViews': const ['web'],
        };
      default:
        return _hostCallDelegate.handleHostCall(pluginId, method, data);
    }
  }

  /// 已激活插件以运行时清单为准；激活中的插件用安装记录里的清单兜底。
  List<V2Permission> _declaredPermissions(String pluginId) {
    final host = _hosts[pluginId];
    if (host != null) return host.manifest.toV2Permissions();
    final activation = _activationPermissions[pluginId];
    if (activation != null) return activation;
    final installed = _installed[pluginId];
    if (installed != null && installed.permissions.isNotEmpty) {
      return installed.permissions;
    }
    return const <V2Permission>[];
  }

  /// 插件声明过的权限视为已授权；私网访问需要用户单独授权，默认拒绝。
  bool _permissionGranted(String pluginId, String key) {
    if (key.isEmpty) return false;
    final matched = _declaredPermissions(
      pluginId,
    ).where((p) => p.key == key || p.name == key).toList();
    if (matched.isEmpty) return false;
    if (matched.any((p) => p.name == 'network.private')) return false;
    return true;
  }

  List<Map<String, dynamic>> _grantedPermissions(String pluginId) {
    return _declaredPermissions(pluginId)
        .where(
          (p) => _permissionGranted(pluginId, p.key.isEmpty ? p.name : p.key),
        )
        .map((p) => {'key': p.key, 'name': p.name, 'status': 'granted'})
        .toList();
  }

  /// 插件通知宿主「条目可见性/Provider 注册已变化」。
  ///
  /// 洛雪兼容环境在切换洛雪音源后会重新 `ctx.providers.register` 并调用
  /// `ctx.entries.invalidate()`；宿主必须重新回填注册表，否则新注册的
  /// Provider 不会进入音源列表，表现为「切了音源还是搜不到歌」。
  Future<void> _invalidateEntries(String pluginId) async {
    final host = _hosts[pluginId];
    if (host != null) {
      // 宿主调用发生在 JS 的 sendMessage 回调栈里，此时直接 evaluate 会重入
      // QuickJS（flutter_js 对重入敏感，_handleV2HostCall 也是用 Timer 绕开）。
      // 延到下一个事件循环再回填注册表，既避免破坏正在执行的 JS 上下文，
      // 也让插件的 await 立即返回。
      unawaited(
        Future<void>.delayed(Duration.zero).then((_) async {
          try {
            await host.syncRegistrationsFromJs();
          } catch (e) {
            print(
              '[V3PluginService] entries.invalidate 回填注册表失败 '
              'plugin=$pluginId: $e',
            );
          }
        }),
      );
    }
    _uiEventController.add({
      'type': 'entriesInvalidated',
      'pluginId': pluginId,
      'data': <String, dynamic>{},
    });
  }

  /// 当前选中的音源/Provider（CeruMusic 的 SourceSelection）。
  ///
  /// MintMusic 宿主没有多平台实现并存的「选中」概念，插件读到的永远是
  /// 空选择；与 CeruMusic 的 `readPluginSelection()` 语义保持一致——
  /// 返回结构而不是抛错，插件才能把它当作「尚未选择」处理。
  Map<String, dynamic> _currentSelection() {
    return <String, dynamic>{'selectedSource': null, 'selectedProvider': null};
  }

  /// 宿主当前可用的音源列表（供插件的 ctx.music.sources() 使用）。
  List<Map<String, dynamic>> _musicSources() {
    final out = <Map<String, dynamic>>[];
    _hosts.forEach((pluginId, host) {
      for (final providerId in host.supportedSources) {
        out.add({
          'id': providerId,
          'providerId': providerId,
          'pluginId': pluginId,
          'name': providerId,
        });
      }
    });
    return out;
  }

  Map<String, dynamic> _capability(String name) {
    const methods = <String, List<String>>{
      'app': ['getInfo'],
      'config': ['get', 'set'],
      'http': ['request'],
      'storage': ['get', 'set', 'delete'],
      'permissions': ['query'],
      'ui': ['notify'],
      'player': ['play', 'pause', 'next', 'previous'],
      'library': ['playlists'],
    };
    final list = methods[name];
    return {
      'name': name,
      'available': list != null,
      'methods': list ?? const <String>[],
    };
  }

  void dispose() {
    for (final subscription in _updateNoticeSubscriptions.values) {
      subscription.cancel();
    }
    _updateNoticeSubscriptions.clear();
    for (final client in _isolateClients.values) {
      unawaited(client.stop());
    }
    _isolateClients.clear();
    for (final host in _hosts.values) {
      host.dispose();
    }
    _hosts.clear();
    for (final store in _guestStores.values) {
      store.dispose();
    }
    _guestStores.clear();
    _hostCallDelegate.dispose();
    _localServer.dispose();
    _wasm.dispose();
    _uiEventController.close();
  }
}
