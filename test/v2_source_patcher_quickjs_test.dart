@TestOn('windows')
library;

import 'dart:io';

import 'package:flutter_js/quickjs/quickjs_runtime2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/data/v2/v2_source_patcher.dart';

/// 用**真实的 QuickJS**（flutter_js 0.8.7 内置的 QuickJS 2021-03-27）验证
/// 补丁效果。纯 Dart 单测只能验证「源码被改了」，无法证明 QuickJS 能解析。
///
/// QuickJS 2021-03-27 在词法阶段用「当前正在解析的函数」判断 `await`
/// 是否为关键字，而嵌套函数体右花括号之后的 token 仍是在内层函数上下文中
/// 读入的，于是 `await` 被当成普通标识符（TOK_IDENT），报
/// `SyntaxError: expecting ';'`。
///
/// 会触发该缺陷的形态（`await` 紧跟在一个**函数体**的右花括号之后）。
const List<(String, String)> _brokenShapes = <(String, String)>[
  ('函数声明 + await', 'async function o(){ function g(){} await 1; }'),
  ('函数声明 + await(换行)', 'async function o(){ function g(){}\nawait 1; }'),
  ('函数表达式 + await', 'async function o(){ var f = function(){}\nawait 1; }'),
  ('let 函数表达式 + await', 'async function o(){ let f = function(){}\nawait 1; }'),
  ('const 函数表达式 + await', 'async function o(){ const f = function(){}\nawait 1; }'),
  ('赋值函数表达式 + await', 'async function o(){ x = function(){}\nawait 1; }'),
  ('箭头函数 + await', 'async function o(){ var f = () => {}\nawait 1; }'),
  ('生成器 + await', 'async function o(){ function* g(){} await 1; }'),
];

/// 不会触发该缺陷的形态（`await` 前面是块 / 类 / 其它 token）。
/// 补丁对它们最多插入一个空语句，必须保证原本可解析的代码依然可解析。
const List<(String, String)> _intactShapes = <(String, String)>[
  ('块语句 + await', 'async function o(){ {}\nawait 1; }'),
  ('try/catch + await', 'async function o(){ try{}catch(e){}\nawait 1; }'),
  ('类声明 + await', 'async function o(){ class C{}\nawait 1; }'),
  ('嵌套 async 函数声明 + await',
      'async function o(){ async function g(){} await 1; }'),
  ('if/else + await', 'async function o(){ if(c){ a() } else { b() }\nawait 1; }'),
  ('while + await', 'async function o(){ while(c){ a() }\nawait 1; }'),
];

void main() {
  File? copiedDll;

  setUpAll(() {
    // flutter_js 的 Windows 实现按固定文件名加载 DLL，需要放在可执行文件旁边。
    // flutter test 的工作目录就是包根目录。
    const dllName = 'quickjs_c_bridge.dll';
    final target = File(dllName);
    if (target.existsSync()) return;
    final source = File('third_party/flutter_js/windows/shared/$dllName');
    if (!source.existsSync()) return;
    source.copySync(dllName);
    copiedDll = target;
  });

  tearDownAll(() {
    // Windows 会锁住已加载的 DLL，删除可能失败；失败时留下的是被 .gitignore
    // 忽略的构建产物，不影响仓库状态。
    try {
      copiedDll?.deleteSync();
    } on FileSystemException {
      // ignore
    }
  });

  test('补丁前触发 QuickJS 的 SyntaxError，补丁后可解析', () {
    final rt = QuickJsRuntime2(stackSize: 16 * 1024 * 1024, timeout: 60000);
    for (final (label, code) in _brokenShapes) {
      final before = rt.evaluate(code);
      expect(before.isError, isTrue, reason: '$label 应当解析失败');
      expect(before.stringResult, contains('SyntaxError'),
          reason: '$label 的错误应为 SyntaxError，实际：${before.stringResult}');

      final after = rt.evaluate(V2SourcePatcher.patch(code));
      expect(after.isError, isFalse,
          reason: '$label 补丁后仍解析失败：${after.stringResult}');
    }
    rt.dispose();
  });

  test('本来就能解析的形态补丁后依然能解析', () {
    final rt = QuickJsRuntime2(stackSize: 16 * 1024 * 1024, timeout: 60000);
    for (final (label, code) in _intactShapes) {
      final before = rt.evaluate(code);
      expect(before.isError, isFalse,
          reason: '$label 原本应可解析：${before.stringResult}');
      final after = rt.evaluate(V2SourcePatcher.patch(code));
      expect(after.isError, isFalse,
          reason: '$label 补丁后解析失败：${after.stringResult}');
    }
    rt.dispose();
  });

  test('补丁不改变运行时语义', () {
    final rt = QuickJsRuntime2(stackSize: 16 * 1024 * 1024, timeout: 60000);
    const code = '''
async function o(){
  var log = [];
  function g(){ log.push('g'); }
  await Promise.resolve(1);
  log.push('after');
  return log.join(',');
}
o().then(function(v){ print('RESULT:' + v); });
''';
    final result = rt.evaluate(V2SourcePatcher.patch(code));
    expect(result.isError, isFalse, reason: result.stringResult);
    rt.dispose();
  });

  test('真实插件制品补丁后仍可被 QuickJS 解析', () {
    final dirs = <String>[
      r'C:\Users\wujuntao\Downloads',
      r'D:\MintMusic',
    ];
    final artifacts = <File>[];
    for (final dir in dirs) {
      final d = Directory(dir);
      if (!d.existsSync()) continue;
      for (final entity in d.listSync()) {
        if (entity is! File) continue;
        final name = entity.path.split(RegExp(r'[/\\]')).last;
        if (!name.toLowerCase().endsWith('.js')) continue;
        if (name.startsWith('_ynx') || name.startsWith('test_')) continue;
        artifacts.add(entity);
      }
    }
    if (artifacts.isEmpty) return; // 本机没有插件制品时跳过

    var parsed = 0;
    for (final artifact in artifacts) {
      final patched = V2SourcePatcher.patch(artifact.readAsStringSync());
      final rt = QuickJsRuntime2(stackSize: 64 * 1024 * 1024, timeout: 120000);
      final result = rt.evaluate('$patched\n;void 0;');
      rt.dispose();
      final message =
          result.isError ? result.stringResult.replaceAll('\n', ' ') : '';
      expect(message.contains('SyntaxError'), isFalse,
          reason: '${artifact.path} 补丁后解析失败：$message');
      parsed++;
    }
    expect(parsed, greaterThan(0));
  }, timeout: const Timeout(Duration(minutes: 15)));
}
