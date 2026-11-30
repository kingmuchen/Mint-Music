import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 澜音 v2 内嵌 LX 音源通过 @ceru/legacy-http 发 POST（如 QQ 签名搜索）。
/// 必须把对象 body JSON.stringify 并设 application/json，否则 Dart 宿主
/// 会按表单编码，签名与 body 不一致 → QQ 返回 code=500001、搜索不到歌曲。
void main() {
  late String prelude;

  setUpAll(() {
    prelude = File(
      '${Directory.current.path}/lib/features/plugin/platform/v2_prelude.dart',
    ).readAsStringSync();
  });

  test('legacy httpFetch 对对象 body 做 JSON.stringify 并设 Content-Type', () {
    expect(prelude, contains("body = JSON.stringify(body);"));
    expect(prelude, contains("headers['Content-Type'] = 'application/json'"));
    // form 走 urlencoded
    expect(prelude,
        contains("headers['Content-Type'] = 'application/x-www-form-urlencoded'"));
  });

  test('legacy httpFetch 过滤危险的继承键', () {
    expect(prelude, contains("opts.headers[k] != null"));
  });
}
