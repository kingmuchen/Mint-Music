import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/platform/v2_prelude.dart';

/// v2 插件的网易 eapi（RSA encSecKey）与 QQ 歌词（QRC 解密后 unzipSync）都要求
/// 同步加密/解压。旧桥是异步 Promise → 结果为空 → 网易请求失败、歌词解密失败。
void main() {
  late String prelude;
  late String engine;

  setUpAll(() {
    prelude = File(
      '${Directory.current.path}/lib/features/plugin/platform/v2_prelude.dart',
    ).readAsStringSync();
    engine = File(
      '${Directory.current.path}/lib/features/plugin/platform/js_engine_service.dart',
    ).readAsStringSync();
  });

  test('同步 AES-128 实现存在（ECB/CBC）', () {
    expect(prelude, contains('function __aesEncryptSync(data, mode, key, iv)'));
    expect(prelude, contains("String(mode).toLowerCase().indexOf('cbc') >= 0"));
    expect(prelude, contains('__aesExpandKey'));
    // createCipheriv.final 走同步 AES，而非异步 Promise
    expect(prelude, contains('__aesEncryptSync(merged, algorithm, key, iv)'));
    expect(prelude, isNot(contains('cerumusic.utils.crypto.aesEncrypt(merged, algorithm, key, iv)')));
    // 返回值必须是 Node Buffer 语义（toString('hex') 可用）：裸 Uint8Array 的
    // toString 会输出 "188,43,203,..." 逗号串，网易 eapi 的 params 因此无效，
    // 服务端返回空 body，插件侧 JSON.parse('') 抛 "unexpected end of input"。
    expect(prelude, contains('return __mintDigestBytes('));
  });

  test('同步 inflate 实现存在并接入 unzipSync', () {
    expect(prelude, contains('function __mintInflateSync(input)'));
    // unzipSync 必须返回带 Node Buffer 语义（toString(encoding)）的字节对象，
    // 否则 QQ 的 QRC 歌词会拿到 "239,187,191,..." 这种逗号串。
    expect(
      prelude,
      contains('unzipSync: function(data) { return __mintInflateBytes(data); }'),
    );
    expect(
      prelude,
      contains('return __mintDigestBytes(__mintInflateSync(input));'),
    );
  });

  test('同步 RSA 桥已注册且 publicEncrypt 返回 Buffer', () {
    expect(engine, contains("_runtime!.onMessage('syncCrypto', _handleSyncCrypto)"));
    expect(engine, contains('String _handleSyncCrypto(dynamic args)'));
    expect(prelude, contains("action: 'rsaEncrypt'"));
    expect(prelude, contains('return Buffer.from(__base64ToBytes'));
  });

  test('@ceru/crypto 的 AES-128-ECB 与 Node crypto 逐字节一致（网易 eapi）',
      () async {
    final node = await Process.run('node', ['--version']);
    if (node.exitCode != 0) markTestSkipped('当前环境没有 node，跳过 JS 契约校验');
    final dir = await Directory.systemTemp.createTemp('mintmusic-v2-crypto');
    try {
      final file = File('${dir.path}/crypto.js');
      await file.writeAsString('''
globalThis.sendMessage = function () { return ''; };
globalThis.cerumusic = { utils: { crypto: { randomBytes: function (n) {
  var a = new Uint8Array(n);
  for (var i = 0; i < n; i++) a[i] = i;
  return a;
} } } };
${V2Prelude.bootstrap()}
var nodeCrypto = require('crypto');
function mintAes(text, key) {
  var cipher = __mintCryptoModule.createCipheriv('aes-128-ecb', key, null);
  return cipher.update(text).toString('hex') + cipher.final().toString('hex');
}
function nodeAes(text, key) {
  var cipher = nodeCrypto.createCipheriv('aes-128-ecb', key, null);
  return cipher.update(text).toString('hex') + cipher.final().toString('hex');
}
var bad = [];
['', 'a', 'short-plain', '0123456789abcdef', 'x'.repeat(64), '中文测试'].forEach(function (s) {
  if (mintAes(s, 'e82ckenh8dichen8') !== nodeAes(s, 'e82ckenh8dichen8')) {
    bad.push('len=' + s.length);
  }
});
// 网易云 eapi 的 params：path + 密文 + md5，密钥固定 e82ckenh8dichen8。
var path = '/api/login/qrcode/unikey';
var payload = JSON.stringify({ type: 3, e_r: false, header: { os: 'pc' } });
var digest = __mintCryptoModule.createHash('md5')
  .update('nobody' + path + 'use' + payload + 'md5forencrypt').digest('hex');
var plain = path + '-36cd479b6b5-' + payload + '-36cd479b6b5-' + digest;
if (mintAes(plain, 'e82ckenh8dichen8') !== nodeAes(plain, 'e82ckenh8dichen8')) {
  bad.push('eapi-params');
}
if (mintAes(plain, 'e82ckenh8dichen8').indexOf(',') >= 0) bad.push('hex-format');
console.log(JSON.stringify({ bad: bad }));
''');
      final result = await Process.run(
        'node',
        [file.path],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final out = jsonDecode(result.stdout.toString().trim()) as Map<String, dynamic>;
      expect(out['bad'], isEmpty, reason: '宿主 AES 与 Node crypto 不一致');
    } finally {
      if (dir.existsSync()) await dir.delete(recursive: true);
    }
  });
}
