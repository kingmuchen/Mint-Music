import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/data/v2/js_source_scanner.dart';
import 'package:mintmusic/features/plugin/data/v2/v2_source_patcher.dart';

/// 取源码中「代码区」的内容（剔除字符串 / 模板 / 注释 / 正则）。
String _codeOnly(String source) {
  final scanner = JsSourceScanner(source);
  final buffer = StringBuffer();
  for (final token in scanner.tokens) {
    switch (token.kind) {
      case JsTokenKind.identifier:
      case JsTokenKind.number:
      case JsTokenKind.punctuator:
        buffer.write(source.substring(token.start, token.end));
        buffer.write(' ');
      case JsTokenKind.string:
      case JsTokenKind.template:
      case JsTokenKind.comment:
      case JsTokenKind.regexp:
        break;
    }
  }
  return buffer.toString();
}

void main() {
  group('BigInt 改写只作用于代码区', () {
    test('字符串字面量里的 <数字>n 不会被改写', () {
      const sample = r'''
var key = 'W6n+gCk9W7q';
var table = 'ZN0n';
var mixed = 'a1n' + 2n;
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains("'W6n+gCk9W7q'"));
      expect(patched, contains("'ZN0n'"));
      // 字符串保持原样，代码里的 BigInt 字面量被去掉了 n
      expect(patched, contains("'a1n' + 2"));
    });

    test('base64 资源不会被截断', () {
      // 真实制品「聆澜-AppleMusic.js」里的图标资源：
      // 旧实现会把 ...WX7n+eexeSw... 截成 ...WX7+eexeSw...，
      // 最终在 decodeURIComponent 处抛 malformed UTF-8。
      const sample =
          'var v = "iVBORw0KGgoAAAANSUhEUgAABAAAAAQACAIAAADwf7zUAAAgAElEQVR42uzdSXAcWX7n+eexeSwAiX0HAhuTlUkmK7NNZWq1mS7TJ";';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains('WX7n+eexeSw'));
      expect(patched, isNot(contains('WX7+eexeSw')));
    });

    test('代码区里的 BigInt 字面量被改写', () {
      const sample = r'''
var a = 1n;
var b = 0x1fn;
var c = 1.5n;
var d = 1e3n;
var e = 2654435769n;
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains('var a = 1;'));
      expect(patched, contains('var b = 0x1f;'));
      expect(patched, contains('var c = 1.5;'));
      expect(patched, contains('var d = 1e3;'));
      expect(patched, contains('var e = 2654435769;'));
    });

    test('BigInt(...) 构造函数被换成 Number(...)', () {
      const sample = r'''
var x = BigInt(42);
var y = BigInt("0xffffffffffffffff");
var z = BigInt("0x" + s);
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains('var x = Number(42);'));
      expect(patched, contains('var y = Number("0xffffffffffffffff");'));
      expect(patched, contains('var z = Number("0x" + s);'));
    });

    test('字符串 / 模板 / 注释 / 正则里的 BigInt 不受影响', () {
      const sample = r'''
// BigInt(1) 注释里的
/* BigInt(2) 块注释里的 */
var s = "BigInt(3)";
var t = `BigInt(4) ${1n}`;
var r = /BigInt(5)n/;
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains('// BigInt(1) 注释里的'));
      expect(patched, contains('/* BigInt(2) 块注释里的 */'));
      expect(patched, contains('"BigInt(3)"'));
      expect(patched, contains(r'`BigInt(4) ${1}`'));
      expect(patched, contains('/BigInt(5)n/'));
    });

    test('成员访问与自定义声明不会被改名', () {
      const sample = r'''
var a = obj.BigInt(1);
var BigInt = function (v) { return v; };
var b = BigInt(2);
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains('obj.BigInt(1)'));
      expect(patched, contains('var BigInt = function (v)'));
      expect(patched, contains('var b = BigInt(2)'));
    });
  });

  group('QuickJS await 词法缺陷修复', () {
    test('函数声明后紧跟 await 时补分号', () {
      const sample = 'async function o(){ function g(){} await 1; }';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains(';await 1;'));
    });

    test('函数表达式后紧跟 await 时补分号', () {
      const sample = 'async function o(){ var f = function(){}\nawait 1; }';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains(';await 1;'));
    });

    test('箭头函数后紧跟 await 时补分号', () {
      const sample = 'async function o(){ var f = () => {}\nawait p(); }';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains(';await p();'));
    });

    test('生成器函数后紧跟 await 时补分号', () {
      const sample = 'async function o(){ function* g(){} await 1; }';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains(';await 1;'));
    });

    test('不是 await 的场景不会被改写', () {
      const sample = r'''
async function o(){
  if (c) await x();
  var a = obj.await;
  var o = { await: 1 };
  var await = 2;
}
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains('if (c) await x();'));
      expect(patched, contains('obj.await'));
      expect(patched, contains('{ await: 1 }'));
      expect(patched, contains('var await = 2;'));
    });

    test('注释隔开的 } 与 await 也能识别', () {
      const sample = 'async function o(){ function g(){}\n// c\nawait 1; }';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains(';await 1;'));
    });
  });

  group('既有行为不回退', () {
    test('removes BigInt literals and swaps MRC decrypt', () {
      const sample = r'''
var DELTA = 2654435769n;
var key = [27303562373562475n, 18014862372307051n];
var x = BigInt(42);
var y = BigInt("0xffffffffffffffff");
var toLong = (str) => BigInt("0x" + str);
var decrypt = (data) => {
  return data;
};
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(_codeOnly(patched), isNot(contains(RegExp(r'(\d+)n\b'))));
      expect(patched, contains('var DELTA = 2654435769;'));
      expect(patched, contains('[MintMusic patch]'));
      expect(patched, contains('__u64MulSmall'));
    });

    test('patches the real 洛雪兼容环境 1.2.3 artifact', () {
      final file = File(r'C:\Users\wujuntao\Downloads\洛雪兼容环境1.2.3 (1).js');
      if (!file.existsSync()) return;
      final patched = V2SourcePatcher.patch(file.readAsStringSync());
      // 代码区不再有 BigInt 字面量
      expect(_codeOnly(patched), isNot(contains(RegExp(r'(\d+)n\b'))));
      expect(patched, contains('[MintMusic patch]'));
      expect(patched, contains('keyArr = __mintKeyArr;'));
      expect(patched, contains('capability && capability.qualities.length'));
    }, skip: !Platform.isWindows);

    test('酷狗歌词域名升级为 https', () {
      // 明文歌词域名在运营商网络下常被阻断，插件会对非 200 重试 6 次，
      // 一次歌词请求就能把 30s 的插件调用预算耗尽。
      const sample = r'''
var u = `http://lyrics.kugou.com/search?ver=1&keyword=${name}`;
var v = `http://lyrics.kugou.com/download?ver=1&id=${id}`;
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, isNot(contains('http://lyrics.kugou.com/')));
      expect(patched, contains('https://lyrics.kugou.com/search'));
      expect(patched, contains('https://lyrics.kugou.com/download'));
    });

    test('酷狗歌词域名升级不影响其它酷狗接口', () {
      const sample = r'''
var a = "http://mobilecdn.kugou.com/api/v3/special/info";
var b = "http://mobileservice.kugou.com/api/v3/search/song";
''';
      final patched = V2SourcePatcher.patch(sample);
      expect(patched, contains('http://mobilecdn.kugou.com/api/v3/special/info'));
      expect(patched, contains('http://mobileservice.kugou.com/api/v3/search/song'));
    });
  });
}
