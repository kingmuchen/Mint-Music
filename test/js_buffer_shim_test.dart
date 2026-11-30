import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

/// 真机 JS 运行时的 **Buffer / zlib 语义**回归。
///
/// 背景：真机是 QuickJS，没有 Node 的 `Buffer` 与 `zlib`。
/// 宿主只能自己垫一层，而这层垫片的语义一旦不对，酷狗 krc / QQ QRC 歌词
/// 就会静默失败：
///   * `zlib.inflate(buf, cb)` 只提供同步版 → 插件里的 Promise 永不 settle
///     → 歌词请求挂到超时（「有歌无词」）。
///   * `Buffer.toString(encoding)` 不按 encoding 解码 → 中文歌词变成
///     "239,187,191,..." 逗号串。
///   * `slice/subarray` 返回普通数组 → 同上，字节被当成文本模板。
void main() {
  late String host;
  late String prelude;

  setUpAll(() {
    host = File(
      '${Directory.current.path}/lib/features/plugin/platform/js_engine_service.dart',
    ).readAsStringSync();
    prelude = File(
      '${Directory.current.path}/lib/features/plugin/platform/v2_prelude.dart',
    ).readAsStringSync();
  });

  group('宿主 Buffer 垫片（js_engine_service.dart）', () {
    test('toString 支持 hex / base64 / base64url / latin1 / ascii，默认 utf-8', () {
      expect(host, contains("if (enc === 'base64') return __bytesToBase64(arr);"));
      expect(host, contains("if (enc === 'base64url') return __bytesToBase64Url(arr);"));
      expect(host, contains("if (enc === 'hex') return __bytesToHex(arr);"));
      expect(
        host,
        contains("if (enc === 'latin1' || enc === 'binary') return __bytesToLatin1(arr);"),
      );
      expect(host, contains("if (enc === 'ascii') return __bytesToAscii(arr);"));
      // 默认分支必须是 UTF-8 解码（中文歌词靠它）。
      expect(host, contains('return __bytesToString(arr);'));
      expect(host, contains('function __bytesToString(bytes)'));
      expect(host, contains('function __bytesToLatin1(bytes)'));
      expect(host, contains('function __bytesToAscii(bytes)'));
      expect(host, contains('function __latin1ToBytes(str)'));
      expect(host, contains('function __bytesToBase64Url(bytes)'));
    });

    test('slice / subarray 返回的仍然是 Buffer（保住 toString 语义）', () {
      expect(host, contains('arr.slice = cut;'));
      expect(host, contains('arr.subarray = cut;'));
      expect(
        host,
        contains('return __makeBuffer(Array.prototype.slice.call(arr, begin, end));'),
      );
    });

    test('Buffer.from 支持 Uint8Array / ArrayBuffer', () {
      expect(host, contains('if (data instanceof Uint8Array)'));
      expect(host, contains('data instanceof ArrayBuffer'));
    });

    test('base64 解码兼容 base64url 字符', () {
      expect(host, contains(".replace(/-/g, '+').replace(/_/g, '/')"));
    });
  });

  group('v2 前导（v2_prelude.dart）', () {
    test('zlib 同时支持同步与回调两种用法', () {
      expect(prelude, contains('function __mintMaybeCallback(callback, fn)'));
      expect(prelude, contains('inflate: function(data, callback)'));
      expect(prelude, contains('unzip: function(data, callback)'));
      expect(prelude, contains('unzlib: function(data, callback)'));
      expect(prelude, contains('deflate: function(data, callback)'));
      // 同步版（QQ 的 unzipSync）也必须存在。
      expect(prelude, contains('unzipSync: function(data)'));
      expect(prelude, contains('inflateSync: function(data)'));
    });

    test('zlib 结果按 Node Buffer 语义返回（toString(encoding) 可用）', () {
      expect(prelude, contains('function __mintInflateBytes(input)'));
      expect(
        prelude,
        contains('return __mintDigestBytes(__mintInflateSync(input));'),
      );
    });

    test('字节对象的 slice / subarray 保留 toString 语义', () {
      expect(prelude, contains('out.slice = function(begin, end)'));
      expect(prelude, contains('out.subarray = function(begin, end)'));
      expect(
        prelude,
        contains('__mintDigestBytes(Uint8Array.prototype.slice.call(out, begin, end))'),
      );
      expect(
        prelude,
        contains('__mintDigestBytes(Uint8Array.prototype.subarray.call(out, begin, end))'),
      );
    });
  });
}
