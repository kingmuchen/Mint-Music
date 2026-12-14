import 'dart:convert';

import '../../../settings/domain/models/plugin_info.dart';
import '../../domain/v3/v3_models.dart';
import '../v2/v2_source_patcher.dart';
import '../../platform/js_engine_service.dart';
import '../../platform/v3_lodash.dart';
import '../../platform/v3_prelude.dart';
import 'v3_artifact_reader.dart';

/// v3 插件运行时宿主。
///
/// 复用 v2 的 QuickJS 引擎、沙箱能力桥与 Provider 注册表，仅把清单描述和
/// 逻辑入口换成 v3 契约。这样已有音源插件无需为 Flutter 端单独打包，
/// 而 Electron 专有能力在 prelude 中明确不可用。
class V3PluginHost {
  final JsEngineService engine;
  final String pluginId;
  final V3Artifact artifact;

  final Map<String, List<String>> _providerMethods = {};
  final Set<String> _actions = {};
  final Set<String> _importers = {};

  bool _activated = false;

  V3PluginHost({
    required this.engine,
    required this.pluginId,
    required this.artifact,
  });

  bool get isActivated => _activated;
  V3Manifest get manifest => artifact.manifest;
  Map<String, List<String>> get providerMethods =>
      Map.unmodifiable(_providerMethods);
  Set<String> get actions => Set.unmodifiable(_actions);
  Set<String> get playlistImporters => Set.unmodifiable(_importers);
  List<String> get supportedSources => manifest.providerIds;

  /// 清单里声明的音源（含各自音质列表），缓存以免每次播放都重新解析。
  late final List<PluginSource> _declaredSources = manifest.toPluginSources();

  /// 插件为某个 Provider 声明的音质列表（按低 → 高排序）。
  ///
  /// 与 CeruMusic 的 `manifest.contributes.providers[].qualities` 语义一致：
  /// 名称没有内建排名，数组顺序即排名。v3 清单写在
  /// `provides.providers[].qualities`，读取入口统一在 [V3Manifest]。
  List<String> qualitiesFor(String providerId) {
    for (final source in _declaredSources) {
      if (source.name == providerId) {
        return List<String>.from(source.qualities);
      }
    }
    return const <String>[];
  }

  bool supportsProvider(String providerId, String method) =>
      (_providerMethods[providerId] ?? const <String>[]).contains(method);

  static Future<V3PluginHost> load({
    required String code,
    required String pluginId,
    Map<String, dynamic>? config,
    Future<Object?> Function(String method, Map<String, dynamic> data)? onHostCall,
    void Function(String kind, String id, Map<String, dynamic> extra)? onRegister,
    void Function(String kind, String id)? onUnregister,
  }) async {
    final artifact = V3ArtifactReader.readRequired(code);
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
      throw Exception('v3 运行时注入失败: ${injected.stringResult}');
    }

    // Lodash 兼容层供 ctx.utils.lodash 使用，与 CeruMusic v3 SDK 保持一致。
    final lodash = engine.evaluate(V3Lodash.source);
    if (lodash.isError) {
      engine.dispose();
      throw Exception('Lodash 兼容层注入失败: ${lodash.stringResult}');
    }

    final effectiveConfig = <String, dynamic>{...artifact.manifest.config};
    if (config != null) {
      config.forEach((key, value) {
        if (value != null && value.toString().isNotEmpty) {
          effectiveConfig[key] = value;
        }
      });
    }

    final prepare = engine.evaluate(
      V3Prelude.prepareActivation(
        pluginId: pluginId,
        manifest: V3ArtifactReader.manifestToJson(artifact.manifest),
        config: effectiveConfig,
      ),
    );
    if (prepare.isError) {
      engine.dispose();
      throw Exception('v3 上下文创建失败: ${prepare.stringResult}');
    }

    final patchedCode = V2SourcePatcher.patch(code);
    // v3 复用 v2 的 __mintV2Diag，同样保留源码以还原 <eval>:N。
    final sourceBackup = engine.evaluate(
        'globalThis.__mintV2PluginSource = ${jsonEncode(patchedCode)};');
    if (sourceBackup.isError) {
      print('[V3PluginHost] 源码诊断备份失败: ${sourceBackup.stringResult}');
    }
    final evaluation = engine.evaluate('$patchedCode\n;void 0;');
    if (evaluation.isError) {
      engine.dispose();
      throw Exception('v3 插件代码执行失败: ${evaluation.stringResult}');
    }

    final host = V3PluginHost(
      engine: engine,
      pluginId: pluginId,
      artifact: artifact,
    );

    try {
      final result = await engine.callPluginMethod(
        V3Prelude.activateExpression,
        timeout: const Duration(seconds: 45),
      );
      if (result != 'true') {
        throw Exception('activate 未正常完成: $result');
      }
    } catch (e) {
      engine.dispose();
      rethrow;
    }

    host._activated = true;
    await host.syncRegistrationsFromJs();
    return host;
  }

  /// 从 JS 注册表回填能力（v3 复用 v2 的注册表，保持同一套路由语义）。
  Future<void> syncRegistrationsFromJs() async {
    const expr = r'''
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
  return JSON.stringify({
    providers: out,
    actions: Object.keys(__mintV2Actions),
    importers: Object.keys(__mintV2Importers)
  });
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
      _actions.addAll(
        (decoded['actions'] as List?)?.map((e) => e.toString()) ??
            const <String>[],
      );
      _importers.addAll(
        (decoded['importers'] as List?)?.map((e) => e.toString()) ??
            const <String>[],
      );
    } catch (e) {
      print('[V3PluginHost] 回填注册表失败: $e');
    }
  }

  Future<String?> invokeProvider(
    String providerId,
    String methodPath,
    List<Object?> args, {
    Map<String, dynamic>? operation,
  }) async {
    if (!isActivated) throw StateError('插件尚未激活或运行时已隔离: $pluginId');
    final effectiveOperation = operation ?? <String, dynamic>{
      'id': 'op-v3-${DateTime.now().microsecondsSinceEpoch}',
      'deadlineAt':
          DateTime.now().add(const Duration(seconds: 60)).millisecondsSinceEpoch,
      'signal': <String, dynamic>{'aborted': false},
      'source': <String, dynamic>{
        'pluginId': pluginId,
        'runtime': 3,
      },
    };
    final expr =
        '__mintV3InvokeProvider(${_js(providerId)}, ${_js(methodPath)}, '
        '${_js(jsonEncode(args))}, ${_js(jsonEncode(effectiveOperation))})';
    return engine.callPluginMethod(expr,
        timeout: const Duration(seconds: 60));
  }

  /// 用宿主收集的表单值完成插件注册的账号登录，返回插件的 connection JSON。
  Future<String?> loginAccount(
    String accountId,
    Map<String, dynamic> values, {
    Map<String, dynamic>? operation,
  }) async {
    if (!isActivated) throw StateError('插件尚未激活');
    final effectiveOperation = operation ?? <String, dynamic>{
      'id': 'op-v3-account-${DateTime.now().microsecondsSinceEpoch}',
      'deadlineAt':
          DateTime.now().add(const Duration(seconds: 60)).millisecondsSinceEpoch,
      'signal': <String, dynamic>{'aborted': false},
      'source': <String, dynamic>{'pluginId': pluginId, 'runtime': 3},
    };
    final expr = accountLoginExpression(accountId, values, effectiveOperation);
    return engine.callPluginMethod(expr,
        timeout: const Duration(seconds: 60));
  }

  /// 构造账号登录调用表达式。
  ///
  /// `__mintV3AccountLogin` 收的是 JS 对象，不能像 Provider 调用那样再包一层
  /// JSON 字符串，否则插件的 `request.auth.form()` 拿到的是字符串，
  /// `submitted.card` 为 undefined，表现为「请输入卡密」。
  static String accountLoginExpression(
    String accountId,
    Map<String, dynamic> values,
    Map<String, dynamic> operation,
  ) {
    return '__mintV3AccountLogin(${_js(accountId)}, '
        '${jsonEncode(values)}, '
        '${jsonEncode(operation)})';
  }

  Future<String?> invokeAction(
    String actionId,
    Map<String, dynamic> input, {
    Map<String, dynamic>? operation,
  }) async {
    if (!isActivated) throw StateError('插件尚未激活');
    final effectiveOperation = operation ?? <String, dynamic>{
      'id': 'op-v3-${DateTime.now().microsecondsSinceEpoch}',
      'source': <String, dynamic>{'pluginId': pluginId, 'runtime': 3},
    };
    final expr = '__mintV3InvokeAction(${_js(actionId)}, '
        '${_js(jsonEncode(input))}, ${_js(jsonEncode(effectiveOperation))})';
    return engine.callPluginMethod(expr,
        timeout: const Duration(seconds: 60));
  }

  /// 调用 `ctx.playlistImporters.register()` 注册的分页歌单导入器。
  ///
  /// v3 复用 v2 前导的 `__mintV2Importers` 注册表（[V2PluginHost] 同款解析），
  /// 因此直接走同一个求值表达式即可。
  Future<Map<String, dynamic>> invokePlaylistImporter(
    String importerId,
    Map<String, dynamic> input,
  ) async {
    if (!isActivated) throw StateError('插件尚未激活');
    if (!_importers.contains(importerId)) {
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

  /// 导出 Guest 的 bootstrap 模块源码，供 Guest 的独立运行时加载。
  ///
  /// 取出 bootstrap 模块源码的求值表达式。
  ///
  /// 与 CeruMusic 的 `artifact.modules[entry]` 对齐：优先取模块表
  /// `exports.modules[entry]`，其次取全局 `GuestLxModule`（旧打包方式的兼容）。
  static String bootstrapExtractionExpression(String entryName) => '''
(function() {
  var mod = ((typeof exports !== 'undefined' && exports.modules)
      ? exports.modules[${_js(entryName)}] : null);
  if (typeof mod !== 'function' && typeof GuestLxModule !== 'undefined') {
    mod = GuestLxModule;
  }
  return typeof mod === 'function' ? mod.toString() : null;
})()
''';

  /// v3 制品把 bootstrap 作为「附加模块」打进同一个 bundle：
  /// `const GuestLxModule = /* @ceru-self-contained */ async function ...`
  /// 并通过 `exports.modules = { "guest.lx": GuestLxModule }` 暴露。
  Future<String?> extractBootstrapModule(String entryName) async {
    if (!isActivated) return null;
    final raw = await engine.callPluginMethod(
      bootstrapExtractionExpression(entryName),
    );
    return (raw == null || raw == 'null') ? null : raw;
  }

  void dispose() => engine.dispose();

  static String _js(String value) => jsonEncode(value);
}
