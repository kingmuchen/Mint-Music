import 'dart:convert';

import '../../domain/v2/v2_models.dart';
import '../../platform/js_engine_service.dart';
import '../../platform/v2_prelude.dart';
import '../../platform/v3_lodash.dart';
import 'plugin_artifact_reader.dart';
import 'v2_source_patcher.dart';

/// 一个已加载的 v2 插件宿主。
///
/// 与旧版 [PluginHost] 平行存在：旧版执行 `module.exports.musicUrl(...)`，
/// 新版执行 `exports.activate(ctx)` 并通过 `providers.register` 注册的
/// 标准 Provider 方法（`tracks.search` / `tracks.resolve` / `tracks.lyrics`）。
class V2PluginHost {
  final JsEngineService engine;
  final String pluginId;
  final V2Artifact artifact;

  final Map<String, List<String>> _providerMethods = {};
  final Set<String> _actions = <String>{};
  final Set<String> _lyricConverters = <String>{};
  final Set<String> _playlistImporters = <String>{};
  bool _activated = false;

  V2PluginHost({
    required this.engine,
    required this.pluginId,
    required this.artifact,
  });

  V2Manifest get manifest => artifact.manifest;

  bool get isActivated => _activated && engine.isRuntimeHealthy;
  Map<String, List<String>> get providerMethods =>
      Map.unmodifiable(_providerMethods);
  Set<String> get actions => Set.unmodifiable(_actions);
  Set<String> get playlistImporters => Set.unmodifiable(_playlistImporters);

  /// manifest 声明 + 运行时实际注册的 Provider id 的并集。
  Set<String> get supportedSources => <String>{
        ...artifact.manifest.contributes.providers.map((p) => p.id),
        ..._providerMethods.keys,
      };

  /// 宿主内部统一使用的平台短 ID。
  static const Map<String, String> canonicalSourceNames = {
    'wy': '网易云音乐',
    'kg': '酷狗音乐',
    'kw': '酷我音乐',
    'tx': 'QQ音乐',
    'mg': '咪咕音乐',
    'qs': '汽水音乐',
  };

  /// 平台短 ID → 插件里可能使用的 provider id 别名。
  ///
  /// 澜音 / 洛雪兼容环境用 wy/kg/kw/tx/mg/qs，官方 ceru.* 插件用
  /// netease/kugou/kuwo/qq/migu/qishui。不做映射的话官方插件虽然能装上，
  /// 却一个平台都调不通（supportsProvider 永远返回 false）。
  static const Map<String, List<String>> providerIdAliases = {
    'wy': ['netease', '163', 'wy'],
    'kg': ['kugou', 'kg'],
    'kw': ['kuwo', 'kw'],
    'tx': ['qq', 'tx'],
    'mg': ['migu', 'mg'],
    'qs': ['qishui', 'qsvip', 'qs'],
  };

  /// 插件 provider id → 宿主平台短 ID（反向映射，用于 UI 展示与去重）。
  static const Map<String, String> reverseProviderIdAliases = {
    'netease': 'wy',
    '163': 'wy',
    'kugou': 'kg',
    'kuwo': 'kw',
    'qq': 'tx',
    'migu': 'mg',
    'qishui': 'qs',
    'qsvip': 'qs',
  };

  /// 把插件的 provider id 归一到宿主平台短 ID。
  ///
  /// 官方 ceru.* 插件用 netease/kugou/... 这类长 id，来源列表若直接用它，
  /// 会和兼容环境提供的 wy/kg/... 变成两条重复条目（界面上出现两个「网易云音乐」）。
  static String canonicalSourceId(String providerId) {
    final id = providerId.trim();
    return reverseProviderIdAliases[id] ?? id;
  }

  /// 把宿主平台 ID 解析为该插件实际注册/声明的 provider id。
  ///
  /// 解析顺序：运行时注册表 → manifest 声明 → 别名表 → 反向别名。
  String? resolveProviderId(String source) {
    final registered = _providerMethods.keys.toSet();
    final declared =
        artifact.manifest.contributes.providers.map((p) => p.id).toSet();
    if (registered.contains(source) || declared.contains(source)) return source;
    for (final alias in providerIdAliases[source] ?? const <String>[]) {
      if (registered.contains(alias) || declared.contains(alias)) return alias;
    }
    final canonical = reverseProviderIdAliases[source];
    if (canonical != null &&
        (registered.contains(canonical) || declared.contains(canonical))) {
      return canonical;
    }
    return null;
  }

  /// 该插件是否声明/注册了指定来源的某个协议方法。
  bool supportsProvider(String source, String method) {
    final resolved = resolveProviderId(source);
    if (resolved == null) return false;
    final methods = _providerMethods[resolved];
    // 运行时已注册：以运行时方法表为准。
    // （manifest 只声明了 music.search@1 不代表真的实现了 tracks.suggest，
    //  否则调用会抛 "Provider method not found"。）
    if (methods != null) return methods.contains(method);
    // 运行时还没注册（安装预览阶段）：用 manifest 的 protocols 做保守判断。
    final protocols = _protocolsForMethod(method);
    if (protocols.isEmpty) return false;
    return artifact.manifest.contributes.providers
        .where((p) => p.id == resolved)
        .any((p) => protocols.any(p.supportsProtocol));
  }

  /// 协议方法 → manifest 里可能声明的协议名。
  ///
  /// 澜音用 music.list@1 / music.playlist@1 / music.share@1，
  /// 官方 ceru.* 用 music.charts@1 / music.playlists@1，两边都要认。
  static List<String> _protocolsForMethod(String method) {
    switch (method) {
      case 'tracks.search':
        return const ['music.search@1'];
      case 'tracks.resolve':
        return const ['music.resolve@1'];
      case 'tracks.lyrics':
        return const ['music.lyrics@1'];
      case 'tracks.artwork':
      case 'tracks.artworkHires':
        return const ['music.artwork@1'];
      case 'tracks.suggest':
      case 'tracks.hotSearch':
        return const ['music.search@1'];
      case 'playlists.list':
      case 'playlists.get':
      case 'playlists.search':
      case 'playlists.categories':
        return const ['music.playlists@1', 'music.playlist@1', 'music.list@1'];
      case 'charts.list':
      case 'charts.getTracks':
        return const ['music.charts@1', 'music.list@1'];
      case 'sharing.describe':
        return const ['music.share@1'];
      default:
        return const [];
    }
  }

  static Future<V2PluginHost> load({
    required String code,
    required String pluginId,
    Map<String, dynamic>? config,
    Future<Object?> Function(String method, Map<String, dynamic> data)? onHostCall,
    void Function(String kind, String id, Map<String, dynamic> extra)? onRegister,
    void Function(String kind, String id)? onUnregister,
  }) async {
    final artifact = PluginArtifactReader.readRequired(code);
    // v2 单文件制品体积大（洛雪兼容环境约 1MB），放宽 QuickJS 单次执行上限。
    final engine = JsEngineService(quickJsTimeoutMilliseconds: 60000);
    await engine.init();
    engine.setV2Handlers(
      onHostCall: onHostCall,
      onRegister: onRegister,
      onUnregister: onUnregister,
    );

    final injected = engine.injectV2Runtime();
    if (injected.isError) {
      engine.dispose();
      throw Exception('v2 运行时注入失败: ${injected.stringResult}');
    }

    // 与 v3 共用同一份 Lodash 兼容层，供 ctx.utils.lodash 使用。
    final lodash = engine.evaluate(V3Lodash.source);
    if (lodash.isError) {
      engine.dispose();
      throw Exception('Lodash 兼容层注入失败: ${lodash.stringResult}');
    }

    // 对齐 CeruMusic：ctx.config.get() = manifest 默认配置（含签名个性化）
    // 与宿主保存的用户配置浅合并，用户配置优先。
    // 但忽略空值：配置抽屉里留空/误清的字段不能覆盖 manifest 默认值
    // （否则 apiKey/apiUrl 被清空会导致服务返回 401、插件进入冷却）。
    final effectiveConfig = <String, dynamic>{...artifact.manifest.config};
    if (config != null) {
      config.forEach((key, value) {
        if (value != null && value.toString().isNotEmpty) {
          effectiveConfig[key] = value;
        }
      });
    }
    final prepare = engine.evaluate(V2Prelude.prepareActivation(
      pluginId: pluginId,
      manifest: _manifestToJson(artifact.manifest),
      config: effectiveConfig,
    ));
    if (prepare.isError) {
      engine.dispose();
      throw Exception('v2 上下文创建失败: ${prepare.stringResult}');
    }

    // v2 manifest 已经在静态读取阶段解析过；这里仍然执行插件代码以完成
    // register。`;void 0;` 防止 flutter_js 把巨大的 exports 对象经 FFI 回传。
    // 同时把 BigInt 语法打补丁为 QuickJS 可解析的等价实现。
    final patchedCode = V2SourcePatcher.patch(code);
    // 保留补丁后的源码，供 __mintV2Diag 把 <eval>:N 还原成实际代码行。
    final sourceBackup = engine.evaluate(
        'globalThis.__mintV2PluginSource = ${jsonEncode(patchedCode)};');
    if (sourceBackup.isError) {
      print('[V2PluginHost] 源码诊断备份失败: ${sourceBackup.stringResult}');
    }
    final evaluation = engine.evaluate('$patchedCode\n;void 0;');
    if (evaluation.isError) {
      engine.dispose();
      throw Exception('v2 插件代码执行失败: ${evaluation.stringResult}');
    }

    final host = V2PluginHost(
      engine: engine,
      pluginId: pluginId,
      artifact: artifact,
    );

    // 等待 activate(ctx) 的异步初始化与 register 消息完成。
    final activateExpr = '''
(function() {
  try {
    var activate = (typeof exports !== 'undefined' && typeof exports.activate === 'function')
      ? exports.activate
      : (typeof module !== 'undefined' && module.exports && typeof module.exports.activate === 'function'
          ? module.exports.activate : null);
    if (!activate) return Promise.reject(new Error('插件未导出 activate'));
    return Promise.resolve(activate(__mintV2Ctx)).then(function(){ return true; });
  } catch (e) { return Promise.reject(e); }
})()
''';
    try {
      final result = await engine.callPluginMethod(activateExpr,
          timeout: const Duration(seconds: 45));
      if (result == null || result != 'true') {
        throw Exception('activate 未正常完成: $result');
      }
    } catch (e) {
      engine.dispose();
      rethrow;
    }

    host._activated = true;
    await host.syncRegistrationsFromJs();
    print('[V2PluginHost] 插件 ${artifact.manifest.name} 激活成功，'
        'Provider: ${host._providerMethods.keys.join(", ")}');
    return host;
  }

  /// 从 JS 全局注册表回填 Provider/Action 列表。
  ///
  /// register 消息在 activate 期间通过 sendMessage 异步到达，此时宿主对象
  /// 可能尚未被外层服务登记；直接回读 JS 表更可靠。
  Future<void> syncRegistrationsFromJs() async {
    final expr = r'''
(function() {
  var out = {};
  Object.keys(__mintV2Providers).forEach(function(id) {
    var impl = __mintV2Providers[id] || {};
    var methods = [];
    Object.keys(impl).forEach(function(group) {
      var v = impl[group];
      if (v && typeof v === 'object') {
        Object.keys(v).forEach(function(name) {
          if (typeof v[name] === 'function') methods.push(group + '.' + name);
        });
      }
    });
    out[id] = methods;
  });
  return JSON.stringify({ providers: out, actions: Object.keys(__mintV2Actions), importers: Object.keys(__mintV2Importers) });
})()
''';
    final raw = await engine.callPluginMethod(expr);
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final providers = decoded['providers'] as Map? ?? {};
      providers.forEach((key, value) {
        _providerMethods[key.toString()] = (value as List?)
                ?.map((e) => e.toString())
                .toList() ??
            <String>[];
      });
      final actions = decoded['actions'] as List? ?? [];
      _actions.addAll(actions.map((e) => e.toString()));
      final importers = decoded['importers'] as List? ?? [];
      _playlistImporters.addAll(importers.map((e) => e.toString()));
    } catch (e) {
      print('[V2PluginHost] 回填注册表失败: $e');
    }
  }

  static Map<String, dynamic> _manifestToJson(V2Manifest manifest) {
    final encoded = PluginArtifactReader.manifestToJson(manifest);
    return jsonDecode(encoded) as Map<String, dynamic>;
  }

  /// 调用 Provider 的标准方法。
  ///
  /// 返回值是 JSON 字符串（对象/数组）或普通字符串，由调用方按需解析。
  Future<String?> invokeProvider(
    String providerId,
    String methodPath,
    List<Object?> args, {
    Map<String, dynamic>? operation,
  }) async {
    if (!isActivated) {
      throw StateError('插件尚未激活或运行时已隔离: $pluginId');
    }
    // 官方 ceru.* 插件用 netease/kugou/qishui 这类长 id，宿主统一用
    // wy/kg/qs 短 id，这里做一次别名解析再调用。
    final resolvedProviderId = resolveProviderId(providerId) ?? providerId;
    final argsJson = jsonEncode(args);
    if (methodPath == 'tracks.resolve') {
      print('[V2Diag] invokeProvider $pluginId.$resolvedProviderId.$methodPath '
          'args=$argsJson');
    }
    // v2 协议要求宿主始终传入 OperationContext（最后一个参数）。
    // 兼容环境内部会读取 operation.id / operation.signal；缺了它会在
    // `ctx.log.info(`[request:${operation.id}]...`)` 处抛
    // "cannot read property 'id' of undefined"，导致所有播放解析失败。
    final effectiveOperation = operation ?? <String, dynamic>{
      'id': 'op-${DateTime.now().microsecondsSinceEpoch}',
      'deadlineAt':
          DateTime.now().add(const Duration(seconds: 60)).millisecondsSinceEpoch,
      'signal': <String, dynamic>{'aborted': false},
    };
    final operationJson = jsonEncode(effectiveOperation);
    final expr =
        '__mintV2InvokeProvider(${_js(resolvedProviderId)}, ${_js(methodPath)}, ${_js(argsJson)}, ${_js(operationJson)})';
    // 部分音源（歌单/榜单）会在插件内部串行请求多个平台 API 并重试，
    // 30s 容易在真机上超时；放宽到 60s，与插件 operation 默认 120s 对齐。
    return engine.callPluginMethod(expr,
        timeout: const Duration(seconds: 60));
  }

  Future<String?> invokeAction(String actionId, Map<String, dynamic> input) async {
    if (!isActivated) throw StateError('插件尚未激活');
    final expr =
        '__mintV2InvokeAction(${_js(actionId)}, ${_js(jsonEncode(input))})';
    return engine.callPluginMethod(expr,
        timeout: const Duration(seconds: 60));
  }

  /// 调用 `ctx.playlistImporters.register()` 注册的分页歌单导入器。
  Future<Map<String, dynamic>> invokePlaylistImporter(
    String importerId,
    Map<String, dynamic> input,
  ) async {
    if (!isActivated) throw StateError('插件尚未激活');
    if (!_playlistImporters.contains(importerId)) {
      throw StateError('Playlist importer not registered: $importerId');
    }
    final raw = await engine.callPluginMethod(
      '__mintV2InvokeImporter(${_js(importerId)}, ${_js(jsonEncode(input))})',
      timeout: const Duration(seconds: 60),
    );
    if (raw == null || raw == 'null') {
      return <String, dynamic>{'items': <dynamic>[]};
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is List) return <String, dynamic>{'items': decoded};
    } catch (_) {}
    return <String, dynamic>{'items': <dynamic>[]};
  }

  void onRegister(String kind, String id, Map<String, dynamic> extra) {
    switch (kind) {
      case 'provider':
        final raw = extra['methods'];
        _providerMethods[id] = raw is List
            ? raw.map((e) => e.toString()).toList()
            : <String>[];
        break;
      case 'action':
        _actions.add(id);
        break;
      case 'lyric-converter':
        _lyricConverters.add(id);
        break;
      case 'playlist-importer':
        _playlistImporters.add(id);
        break;
    }
  }

  void onUnregister(String kind, String id) {
    switch (kind) {
      case 'provider':
        _providerMethods.remove(id);
        break;
      case 'action':
        _actions.remove(id);
        break;
      case 'lyric-converter':
        _lyricConverters.remove(id);
        break;
      case 'playlist-importer':
        _playlistImporters.remove(id);
        break;
    }
  }

  static String _js(String value) => jsonEncode(value);

  /// 把宿主事件（主题变化等）推送给插件里 `ctx.events.on(...)` 的监听器。
  Future<void> emitEvent(String name, Object? value) async {
    if (!isActivated) return;
    try {
      await engine.callPluginMethod(
        '__mintV2EmitEvent(${_js(name)}, JSON.parse(${_js(jsonEncode(value ?? const <String, dynamic>{}))}))',
      );
    } catch (e) {
      print('[V2PluginHost] 推送事件 $name 失败: $e');
    }
  }

  /// 读取 `exports.surfaces[surfaceId]` 的函数源码，供 WebView 执行插件面板。
  Future<String?> readSurfaceSource(String surfaceId) async {
    if (!isActivated) return null;
    final raw = await engine.callPluginMethod(
      '__mintV2SurfaceSource(${_js(surfaceId)})',
    );
    return (raw == null || raw == 'null') ? null : raw;
  }

  void dispose() => engine.dispose();

  /// 读取注册表中某 Provider 的原始实现引用（供 Guest/share 等高级场景使用）。
  Future<String?> readProviderRaw(String providerId) =>
      engine.callPluginMethod('JSON.stringify(__mintV2Providers[${_js(providerId)}] || null)');

  /// 读取 v2 制品里声明的 schema 资源（设置抽屉表单定义）。
  Future<Map<String, dynamic>?> readSchemaResource(String entry) async {
    if (!isActivated) return null;
    final raw = await engine.callPluginMethod(
      'JSON.stringify((typeof exports !== "undefined" && exports.resources && exports.resources[${_js(entry)}]) ? (exports.resources[${_js(entry)}].value || exports.resources[${_js(entry)}]) : null)',
    );
    if (raw == null || raw == 'null') return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// 导出兼容环境 bootstrap 模块的源码，供 Guest 的独立运行时加载。
  Future<String?> extractBootstrapModule(String entryName) async {
    final expr = '''
(function() {
  var mod = (typeof GuestLxModule !== 'undefined') ? GuestLxModule
    : ((typeof exports !== 'undefined' && exports.modules) ? exports.modules[${_js(entryName)}] : null);
  return typeof mod === 'function' ? mod.toString() : null;
})()
''';
    return engine.callPluginMethod(expr);
  }
}
