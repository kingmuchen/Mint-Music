import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/data/v2/v2_source_patcher.dart';

void main() {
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
    expect(RegExp(r'(\d+)n\b').hasMatch(patched), isFalse);
    expect(patched, contains('var DELTA = 2654435769;'));
    expect(patched, contains('[MintMusic patch]'));
    expect(patched, contains('__u64MulSmall'));
  });

  test('patches the real 洛雪兼容环境 1.2.3 artifact', () {
    final file = File(r'C:\Users\wujuntao\Downloads\洛雪兼容环境1.2.3 (1).js');
    if (!file.existsSync()) return;
    final patched = V2SourcePatcher.patch(file.readAsStringSync());
    expect(RegExp(r'(\d+)n\b').hasMatch(patched), isFalse);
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
}
