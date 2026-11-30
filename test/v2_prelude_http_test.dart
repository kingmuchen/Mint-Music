import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// v2 运行时的 HTTP 查询参数拼接必须与 QuickJS 的 URL polyfill 解耦。
///
/// 回归：之前用 `new URL(url).searchParams.append(...); url = parsed.href`，
/// 但 polyfill 的 href 是构造时写死的字符串（非 live getter），导致查询参数
/// 丢失，聆澜服务收到无参请求后返回 403「当前卡密不支持该平台或音质」。
void main() {
  late String prelude;

  setUpAll(() {
    final file = File(
      '${Directory.current.path}/lib/features/plugin/platform/v2_prelude.dart',
    );
    prelude = file.readAsStringSync();
  });

  test('HTTP 请求使用独立的 appendQueryParams，不依赖 URL.href', () {
    expect(prelude, contains('function appendQueryParams(url, query)'));
    expect(prelude, contains('url = appendQueryParams(url, inp.query);'));
    // 旧的错误写法不能回归
    expect(prelude, isNot(contains('url = parsed.href;')));
  });

  test('URL polyfill 的 href 是 live getter', () {
    expect(
      prelude,
      contains("Object.defineProperty(this, 'href', {"),
    );
    expect(prelude, contains('get: function() { return this.toString(); }'));
  });
}
