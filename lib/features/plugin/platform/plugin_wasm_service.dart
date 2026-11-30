import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:wasm_run_flutter/wasm_run_flutter.dart';

/// CeruMusic v3 插件的 `ctx.wasm.instantiate()` 宿主实现。
///
/// QuickJS 本身没有 WebAssembly，而 Apple Music 插件依赖内嵌的
/// `temari.wasm` / `librempeg.wasm` 做 DRM 解密与 ALAC 软解码。
/// 这里用 `wasm_run` 在原生侧执行模块，并通过同步消息桥把导出函数与
/// 线性内存暴露给 JS。
class PluginWasmService {
  final Map<String, _WasmHolder> _instances = {};
  final Map<String, WasmModule> _modules = {};
  final Map<String, bool> _moduleWasi = {};
  int _seq = 0;
  static Future<void>? _runtimeInit;
  static bool _isolateMode = false;

  /// 后台 Isolate 没有 Flutter binding，不能通过 rootBundle 加载原生库，
  /// 改用 wasm_run 自带的原生库定位（Android 从 app jniLibs 加载）。
  static void enableIsolateMode() {
    _isolateMode = true;
    _runtimeInit = null;
  }

  /// `wasm_run_flutter` 的原生库在 Android 上由 app 的 jniLibs 提供，
  /// 但 Dart 侧仍需显式注册绑定，否则首次 compileWasmModule 会报
  /// "you must execute wasm_run:setup ... before using the library"。
  static Future<void> ensureRuntimeInitialized() {
    final init = _runtimeInit;
    if (init != null) return init;
    final next = WasmRunLibrary.setUp(
      override: false,
      isFlutter: true,
      loadAsset: _isolateMode ? null : rootBundle.load,
    );
    _runtimeInit = next;
    next.catchError((_) {
      _runtimeInit = null;
    });
    return next;
  }

  Future<Map<String, dynamic>> instantiate(
    String pluginCode,
    String resourceName,
  ) async {
    await ensureRuntimeInitialized();
    final bytes = extractResource(pluginCode, resourceName);
    final module = await compileWasmModule(bytes);
    final needsWasi = _needsWasi(module);
    final moduleId = 'wasm-module-${_seq++}';
    _modules[moduleId] = module;
    _moduleWasi[moduleId] = needsWasi;
    final instance = await _builder(module, needsWasi).build();
    final id = _storeInstance(moduleId, instance);
    return _metadata(id, moduleId, instance);
  }

  /// `new WebAssembly.Instance(module)` 需要同步创建独立实例，
  /// 否则同一 module 的多个 Temari 模板会共享内存与状态。
  Map<String, dynamic> createInstanceFromModule(String moduleId) {
    final module = _modules[moduleId];
    if (module == null) throw StateError('WASM module 不存在: $moduleId');
    final instance = _builder(module, _moduleWasi[moduleId] ?? false).buildSync();
    final id = _storeInstance(moduleId, instance);
    return _metadata(id, moduleId, instance);
  }

  WasmInstanceBuilder _builder(WasmModule module, bool needsWasi) {
    final builder = module.builder(
      wasiConfig: needsWasi
          ? WasiConfig(
              captureStdout: true,
              captureStderr: true,
              preopenedDirs: const [],
              webBrowserFileSystem: const {},
            )
          : null,
    );
    for (final import in module.getImports()) {
      if (import.module == 'env' && import.name == 'abort') {
        final funcTy = import.type?.maybeWhen(
          func: (func) => func,
          orElse: () => null,
        );
        if (funcTy == null) continue;
        builder.addImport(
          'env',
          'abort',
          WasmFunction.voidReturn(
            () => throw StateError('Temari WASM abort'),
            params: funcTy.parameters,
            call: ([_]) => throw StateError('Temari WASM abort'),
          ),
        );
      }
    }
    return builder;
  }

  static bool _needsWasi(WasmModule module) => module.getImports().any(
        (import) => import.module == 'wasi_snapshot_preview1',
      );

  String _storeInstance(String moduleId, WasmInstance instance) {
    final id = 'wasm-${_seq++}';
    _instances[id] = _WasmHolder(
      moduleId: moduleId,
      instance: instance,
    );
    return id;
  }

  Map<String, dynamic> _metadata(
    String id,
    String moduleId,
    WasmInstance instance,
  ) {
    final wasi = _moduleWasi[moduleId] ?? false;
    return <String, dynamic>{
      'id': id,
      'moduleId': moduleId,
      // WASI 模块在构建实例时已由 wasm_run 自动执行过 _start/_initialize
      // （见 wasm_run 的 _Instance 构造函数）。JS 侧必须据此跳过插件自己
      // 再调用一次初始化，否则 wasi-libc 会重跑构造函数与数据段初始化，
      // 把 librempeg 的内部堆状态冲掉，无损/高清解码时直接崩溃。
      'wasi': wasi,
      'exports': instance.module
          .getExports()
          .map((export) => {
                'name': export.name,
                'kind': export.kind.name,
              })
          .toList(),
      'memory': _memoryInfo(instance),
    };
  }

  /// 调用导出函数。JS 侧在真正读取某段内存时才按区间调用 [readRanges]，
  /// 避免每次都拷贝并扫描 33MB 线性内存堵住 UI isolate。
  Map<String, dynamic> call(String id, String name, List<Object?> args) {
    final holder = _holder(id);
    final function = holder.instance.getFunction(name);
    if (function == null) throw StateError('WASM 导出函数不存在: $name');
    final memory = _memory(holder.instance);
    final beforeLength = memory?.view.length ?? 0;
    final raw = function.call(args);
    final result = raw.isEmpty
        ? null
        : raw.length == 1
            ? _normalize(raw.first)
            : raw.map(_normalize).toList();
    final afterView = memory?.view;
    Map<String, dynamic>? growth;
    if (afterView != null &&
        afterView.length > beforeLength &&
        memory != null) {
      growth = <String, dynamic>{
        'bytes': afterView.length,
        'pages': memory.lengthInPages,
      };
    }
    return <String, dynamic>{
      'result': result,
      if (growth != null) 'memoryGrew': growth,
    };
  }

  /// 精确读取宿主侧 WASM 内存区间，供 JS 构造 typed-array 时懒加载。
  Map<String, dynamic> readRanges(String id, List<dynamic> ranges) {
    final memory = _memory(_holder(id).instance);
    final view = memory?.view;
    final result = <Map<String, dynamic>>[];
    if (view == null) return <String, dynamic>{'ranges': result};
    for (final item in ranges) {
      if (item is! Map) continue;
      final offset = (item['offset'] as num?)?.toInt() ?? 0;
      final length = (item['length'] as num?)?.toInt() ?? 0;
      if (offset < 0 || length <= 0 || offset + length > view.length) continue;
      result.add(<String, dynamic>{
        'offset': offset,
        // sublistView 只建视图，避免每帧 PCM（ALAC 软解码）都复制一份字节。
        'data': base64Encode(Uint8List.sublistView(view, offset, offset + length)),
      });
    }
    return <String, dynamic>{'ranges': result};
  }

  Map<String, dynamic> readMemory(String id) {
    final memory = _memory(_holder(id).instance);
    if (memory == null) throw StateError('WASM 模块没有导出 memory');
    return <String, dynamic>{'data': base64Encode(memory.view)};
  }

  void writeMemory(String id, String data) {
    final memory = _memory(_holder(id).instance);
    if (memory == null) throw StateError('WASM 模块没有导出 memory');
    final bytes = base64Decode(data);
    if (bytes.length != memory.view.length) {
      throw StateError('WASM memory 大小不匹配: ${bytes.length} != ${memory.view.length}');
    }
    memory.view.setAll(0, bytes);
  }

  /// 只把 JS 侧发生变化的内存区间写回 WASM，避免每次调用都传输整块内存。
  void writeMemoryRanges(String id, List<dynamic> ranges) {
    final memory = _memory(_holder(id).instance);
    if (memory == null) throw StateError('WASM 模块没有导出 memory');
    for (final item in ranges) {
      if (item is! Map) continue;
      final offset = (item['offset'] as num?)?.toInt() ?? 0;
      final bytes = base64Decode(item['data'].toString());
      if (offset < 0 || offset + bytes.length > memory.view.length) {
        throw StateError('WASM memory 写入越界: $offset + ${bytes.length}');
      }
      memory.view.setRange(offset, offset + bytes.length, bytes);
    }
  }

  Map<String, dynamic> growMemory(String id, int pages) {
    final memory = _memory(_holder(id).instance);
    if (memory == null) throw StateError('WASM 模块没有导出 memory');
    memory.grow(pages);
    return <String, dynamic>{
      'pages': memory.lengthInPages,
      'bytes': memory.lengthInBytes,
    };
  }

  void dispose() {
    for (final holder in _instances.values) {
      holder.instance.dispose();
    }
    _instances.clear();
  }

  _WasmHolder _holder(String id) {
    final holder = _instances[id];
    if (holder == null) throw StateError('WASM 实例不存在: $id');
    return holder;
  }

  static WasmMemory? _memory(WasmInstance instance) {
    for (final value in instance.exports.values) {
      if (value is WasmMemory) return value;
    }
    return null;
  }

  static Map<String, dynamic>? _memoryInfo(WasmInstance instance) {
    final memory = _memory(instance);
    if (memory == null) return null;
    return <String, dynamic>{
      'name': 'memory',
      'pages': memory.lengthInPages,
      'bytes': memory.lengthInBytes,
    };
  }

  static Object? _normalize(Object? value) {
    if (value == null ||
        value is String ||
        value is num ||
        value is bool ||
        value is Map ||
        value is List) {
      return value;
    }
    return value.toString();
  }

  /// 从插件源码内嵌的 `const resources = {...}` 中取 base64 资源。
  static Uint8List extractResource(String pluginCode, String name) {
    const marker = 'const resources = ';
    final markerAt = pluginCode.indexOf(marker);
    if (markerAt < 0) throw StateError('插件没有内嵌 resources');
    final start = pluginCode.indexOf('{', markerAt + marker.length);
    if (start < 0) throw StateError('插件 resources 格式错误');

    var depth = 0;
    var inString = false;
    var escaped = false;
    String? quote;
    for (var i = start; i < pluginCode.length; i++) {
      final char = pluginCode[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (char == '\\') {
          escaped = true;
        } else if (quote != null && char == quote) {
          inString = false;
          quote = null;
        }
        continue;
      }
      if (char == '"' || char == "'") {
        inString = true;
        quote = char;
        continue;
      }
      if (char == '{') depth++;
      if (char == '}') {
        depth--;
        if (depth == 0) {
          final decoded = jsonDecode(pluginCode.substring(start, i + 1));
          if (decoded is! Map) throw StateError('插件 resources 格式错误');
          final entry = decoded[name];
          if (entry is! Map || entry['type'] != 'base64') {
            throw StateError('插件缺少 base64 资源: $name');
          }
          return base64Decode(entry['value'].toString());
        }
      }
    }
    throw StateError('插件 resources 缺少结束符');
  }
}

class _WasmHolder {
  final String moduleId;
  final WasmInstance instance;

  const _WasmHolder({required this.moduleId, required this.instance});
}
