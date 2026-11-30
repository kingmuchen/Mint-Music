import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path_provider/path_provider.dart';

import '../../domain/v2/v2_models.dart';
import '../../platform/js_engine_service.dart';
import '../../platform/v2_prelude.dart';
import 'plugin_artifact_reader.dart';
import 'v2_source_patcher.dart';

/// 兼容环境中导入的 LX 音源（Guest）的独立运行时。
///
/// 关键隔离点（对齐 CeruMusic v2 的 GuestStore）：
/// - 每个 Guest 使用**独立的 JS 引擎**，与父插件不共享 realm；
/// - 父插件的 bootstrap 通过 `ctx.expose('lx', ...)` 把 LX 全局投射进 Guest realm；
/// - Guest 只能响应 `musicUrl`，其余宿主能力不可见；
/// - Guest 的网络访问单独授权，且只走 `guest.invokeHost('http.request')`。
class GuestRuntime {
  final String id;
  final JsEngineService engine;
  final String adapterId;
  GuestInfo info;

  GuestRuntime({
    required this.id,
    required this.engine,
    required this.adapterId,
    required this.info,
  });

  bool get isHealthy => engine.isRuntimeHealthy;

  Future<String?> invokeMusicUrl({
    required String source,
    required String quality,
    required Map<String, dynamic> musicInfo,
  }) async {
    final input = {
      'source': source,
      'quality': quality,
      'musicInfo': musicInfo,
    };
    final result = await engine.callPluginMethod(
      '__mintV2CallGuest(${jsonEncode('musicUrl')}, ${jsonEncode(jsonEncode(input))})',
      timeout: const Duration(seconds: 20),
    );
    if (result == null) return null;
    // LX 脚本返回纯 URL 字符串；callPluginMethod 已处理 JSON 字符串解包。
    return result;
  }

  void dispose() => engine.dispose();
}

class GuestStore {
  final String pluginId;
  final V2GuestAdapter adapter;
  final Map<String, GuestRuntime> _guests = {};
  final List<GuestInfo> _infos = [];

  /// bootstrap 模块文件名。v2 兼容环境用 `<pluginId>.bootstrap.js`，
  /// v3 兼容环境的 bootstrap 来自 v3 制品，用 `v3-<pluginId>.bootstrap.js`
  /// 避免与同 id 的 v2 插件互相覆盖。
  final String? bootstrapFileName;

  /// 宿主网络调用：method 为 http.request / http.cancel / notify。
  final Future<Object?> Function(String method, Map<String, dynamic> data)
      onGuestHostCall;

  GuestStore({
    required this.pluginId,
    required this.adapter,
    required this.onGuestHostCall,
    this.bootstrapFileName,
  });

  List<GuestInfo> get guests => List.unmodifiable(_infos);
  String? get selectedId => _infos.where((g) => g.selected).map((g) => g.id).firstOrNull;

  /// 激活 bootstrap 的求值表达式。
  ///
  /// bootstrap 源码由宿主写入固定槽位 `globalThis.__mintGuestBootstrap`
  /// （v3 制品里是 `const GuestLxModule = ...` 这类词法绑定，取不到全局属性），
  /// 同时兼容 v2 旧写法：全局 `GuestLxModule` 或模块表 `exports.modules[entry]`。
  static String bootstrapActivationExpression(String adapterId) => '''
(function() {
  var fn = (typeof globalThis.__mintGuestBootstrap === 'function')
    ? globalThis.__mintGuestBootstrap
    : ((typeof GuestLxModule !== 'undefined' && typeof GuestLxModule === 'function')
        ? GuestLxModule
        : ((typeof exports !== 'undefined' && exports.modules)
            ? exports.modules[${jsonEncode(adapterId)}] : null));
  if (typeof fn !== 'function') return Promise.reject(new Error('缺少 bootstrap 模块: ${adapterId}'));
  globalThis.__mintGuestBootstrap = fn;
  return Promise.resolve(fn(__mintV2Ctx)).then(function(){ return true; });
})()
''';

  Future<void> initialize() async {
    final dir = await _getGuestsDir();
    if (!await dir.exists()) return;
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.guest.js'))
        .toList();
    for (final file in files) {
      final id = file.uri.pathSegments.last.replaceFirst('.guest.js', '');
      try {
        await _startGuest(id, await file.readAsString(), rehydrate: true);
      } catch (e) {
        print('[GuestStore] 恢复 Guest $id 失败: $e');
      }
    }
  }

  Future<Directory> _getGuestsDir() async {
    // 与 PluginService 共用 appDocumentsDir/plugins 根。
    final base = await _pluginsDir();
    final dir = Directory('$base/guests/$pluginId');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<String> _pluginsDir() async {
    // 延迟 import 会引入额外依赖，这里直接复用 path_provider。
    final appDir = await getAppDocs();
    final dir = Directory('${appDir.path}/plugins');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir.path;
  }

  static Future<Directory> Function() getAppDocs =
      getApplicationDocumentsDirectory;

  /// 导入一段裸 LX 脚本作为 Guest。
  Future<GuestInfo> importScript(String code, {String? name}) async {
    if (PluginArtifactReader.tryRead(code) != null) {
      throw const FormatException('兼容环境只接受洛雪(LX)脚本，不能导入 v2 插件');
    }
    if (!_isLxScript(code)) {
      throw const FormatException('不是有效的洛雪(LX)音源脚本');
    }

    final digest = sha256.convert(utf8.encode(code)).toString();
    final id = digest.substring(0, 16);
    final dir = await _getGuestsDir();
    final file = File('${dir.path}/$id.guest.js');
    await file.writeAsString(code);

    final guest = await _startGuest(id, code, rehydrate: false);
    // 默认选中第一个导入的脚本；CeruMusic 里由用户显式 select。
    if (_infos.length == 1) {
      await select(id);
    }
    return guest.info;
  }

  Future<GuestRuntime> _startGuest(
    String id,
    String script, {
    required bool rehydrate,
  }) async {
    final existing = _guests[id];
    if (existing != null) {
      if (existing.isHealthy) return existing;
      existing.dispose();
      _guests.remove(id);
    }

    final engine = JsEngineService(quickJsTimeoutMilliseconds: 30000);
    await engine.init();
    engine.setV2Handlers(
      onHostCall: (method, data) async {
        if (method == 'guest.invokeHost') {
          final inner = data['method']?.toString() ?? '';
          final input = data['input'] is Map
              ? Map<String, dynamic>.from(data['input'])
              : <String, dynamic>{};
          return onGuestHostCall(inner, input);
        }
        if (method == 'guest.ready') {
          final providers = (data['providers'] as List?)
                  ?.whereType<Map>()
                  .map((e) =>
                      ProviderDescriptor.fromJson(Map<String, dynamic>.from(e)))
                  .toList() ??
              <ProviderDescriptor>[];
          final index = _infos.indexWhere((g) => g.id == id);
          if (index >= 0) {
            _infos[index] = _infos[index].copyWith(
              state: GuestState.ready,
              providers: providers,
            );
          }
          return {'ok': true};
        }
        return {'ok': false, 'message': 'Guest 不支持宿主方法: $method'};
      },
    );

    final injected = engine.injectV2Runtime();
    if (injected.isError) {
      engine.dispose();
      throw Exception('Guest 运行时注入失败: ${injected.stringResult}');
    }

    final name = _parseHeader(script, 'name') ?? 'LX 音源';
    final version = _parseHeader(script, 'version') ?? '1.0.0';
    final info = GuestInfo(
      id: id,
      adapterId: adapter.id,
      name: name,
      version: version,
      state: GuestState.stopped,
    );
    _infos.add(info);

    // 1) 激活兼容环境的 bootstrap（guest.lx），它会 ctx.expose('lx', ...)
    //    并调用 ctx.ready({providers})。
    final bootstrapCode = await _readBootstrapModule();
    final bootPrepare = engine.evaluate(V2Prelude.prepareActivation(
      pluginId: id,
      manifest: <String, dynamic>{
        'id': adapter.id,
        'name': adapter.title,
        'version': version,
      },
      config: const <String, dynamic>{},
      // bootstrap 里的 `ctx.scriptInfo` / `ctx.guestId` 用于标识当前洛雪音源，
      // 与 CeruMusic 传给 Guest 的 `info` 对齐。
      scriptInfo: <String, dynamic>{
        'id': id,
        'name': name,
        'version': version,
        'adapterId': adapter.id,
      },
      guestId: id,
    ));
    if (bootPrepare.isError) {
      engine.dispose();
      throw Exception('Guest 上下文创建失败: ${bootPrepare.stringResult}');
    }

    final bootEval = engine.evaluate('$bootstrapCode\n;void 0;');
    if (bootEval.isError) {
      engine.dispose();
      throw Exception('兼容环境 bootstrap 执行失败: ${bootEval.stringResult}');
    }

    final bootActivate = bootstrapActivationExpression(adapter.bootstrap);
    try {
      final bootResult = await engine.callPluginMethod(bootActivate,
          timeout: const Duration(seconds: 30));
      if (bootResult != 'true') {
        throw Exception('bootstrap 激活失败: $bootResult');
      }
    } catch (e) {
      engine.dispose();
      _infos.removeWhere((g) => g.id == id);
      rethrow;
    }

    // 2) 在隔离 realm 里执行 LX 脚本本体（块作用域避免 const 冲突）。
    //    同样打补丁，防止 LX 脚本使用 BigInt 字面量导致解析失败。
    final lxEval = engine.evaluate('{\n${V2SourcePatcher.patch(script)}\n}\n;void 0;');
    if (lxEval.isError) {
      engine.dispose();
      throw Exception('LX 音源执行失败: ${lxEval.stringResult}');
    }

    // 关键：LX 脚本通常在异步请求（如版本检查）完成后才调用
    // `lx.send('inited', {sources})`，bootstrap 收到后才会执行
    // `ctx.ready({providers})`。flutter_js 的 Promise 队列必须由 Dart 主动
    // 泵（executePendingJob），否则 Guest 永远停留在 stopped、providers 为空，
    // 兼容环境的 tracks.resolve 会因“不支持此平台/无能力”而拒绝播放。
    final initDeadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(initDeadline)) {
      engine.executePendingJob();
      final current = _infos.where((g) => g.id == id).firstOrNull;
      if (current != null && current.state == GuestState.ready) break;
      await Future.delayed(const Duration(milliseconds: 50));
    }
    final readyInfo = _infos.where((g) => g.id == id).firstOrNull;
    print('[GuestStore] Guest ${readyInfo?.name} 初始化状态: '
        '${readyInfo?.state.name}, providers=${readyInfo?.providers.length}');

    final runtime = GuestRuntime(
      id: id,
      engine: engine,
      adapterId: adapter.id,
      info: _infos.firstWhere((g) => g.id == id),
    );
    _guests[id] = runtime;
    return runtime;
  }

  Future<String> _readBootstrapModule() async {
    // bootstrap 代码来自父插件制品里的 `GuestLxModule`，由插件服务在加载
    // 父插件时写入临时文件，避免重复解析 1MB 制品。
    final base = await _pluginsDir();
    final file = File('$base/${bootstrapFileName ?? '$pluginId.bootstrap.js'}');
    if (!await file.exists()) {
      throw StateError('未找到兼容环境的 bootstrap 模块: ${file.path}');
    }
    return file.readAsString();
  }

  bool _isLxScript(String code) {
    final lower = code.toLowerCase();
    return lower.contains('lx') &&
        (lower.contains('event_names') ||
            lower.contains('musicurl') ||
            lower.contains('globalthis.lx'));
  }

  String? _parseHeader(String code, String key) {
    final match = RegExp(r'@' + key + r'\s+(.+)$', multiLine: true)
        .firstMatch(code.substring(0, code.length > 4000 ? 4000 : code.length));
    return match?.group(1)?.trim();
  }

  Future<void> select(String? id) async {
    for (var i = 0; i < _infos.length; i++) {
      _infos[i] = _infos[i].copyWith(selected: id != null && _infos[i].id == id);
    }
  }

  Future<void> remove(String id) async {
    _guests[id]?.dispose();
    _guests.remove(id);
    _infos.removeWhere((g) => g.id == id);
    final base = await _getGuestsDir();
    final file = File('${base.path}/$id.guest.js');
    if (await file.exists()) await file.delete();
  }

  /// 兼容环境已停用（运行时销毁）时删除磁盘上的 Guest 脚本。
  ///
  /// [remove] 依赖实例持有的目录与运行时；停用后只剩缓存列表，必须仍能
  /// 把脚本从磁盘删掉，否则重新启用兼容环境时被移除的音源会“复活”。
  static Future<void> deleteStoredScript(String pluginId, String id) async {
    final base = await _pluginsDir();
    final file = File('$base/guests/$pluginId/$id.guest.js');
    if (await file.exists()) await file.delete();
  }

  GuestRuntime? get selectedRuntime {
    final id = selectedId;
    return id == null ? null : _guests[id];
  }

  GuestRuntime? runtimeFor(String guestId) => _guests[guestId];

  void dispose() {
    for (final guest in _guests.values) {
      guest.dispose();
    }
    _guests.clear();
  }
}

extension _GuestInfoCopyWith on GuestInfo {
  GuestInfo copyWith({
    String? id,
    String? adapterId,
    String? name,
    String? version,
    String? author,
    GuestState? state,
    bool? selected,
    List<ProviderDescriptor>? providers,
    String? error,
  }) =>
      GuestInfo(
        id: id ?? this.id,
        adapterId: adapterId ?? this.adapterId,
        name: name ?? this.name,
        version: version ?? this.version,
        author: author ?? this.author,
        state: state ?? this.state,
        selected: selected ?? this.selected,
        providers: providers ?? this.providers,
        error: error ?? this.error,
      );
}
