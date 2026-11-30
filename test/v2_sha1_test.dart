import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

/// 插件侧的 Node `crypto` 语义兼容层。
///
/// QQ 音乐签名 zzcSign 依赖 sha1（`digest().toString('hex')`），
/// 酷我榜单/歌词依赖 `createDecipheriv`，网易云 weapi 依赖
/// `createCipheriv` 且两层共享同一个 IV（IV 不能被就地改写）。
void main() {
  late String prelude;

  setUpAll(() {
    prelude = File(
      '${Directory.current.path}/lib/features/plugin/platform/v2_prelude.dart',
    ).readAsStringSync();
  });

  test('createHash 按算法分发 md5 / sha1 / sha256', () {
    expect(prelude, contains("function __mintMd5Digest(bytes)"));
    expect(prelude, contains("function __mintSha1Digest(bytes)"));
    expect(prelude, contains("function __mintSha256Digest(bytes)"));
    expect(prelude, contains("algo === 'sha256'"));
    expect(prelude, contains("algo === 'sha1' || algo === 'sha-1'"));
    expect(prelude, contains('__mintMd5Digest(merged)'));
    expect(prelude, contains('__mintSha1Digest(merged)'));
  });

  test('SHA1 已知向量（由 JS 实现保证，此处校验源码含标准初始常量）', () {
    // h0..h4 为 SHA-1 标准初始向量
    expect(prelude, contains('0x67452301'));
    expect(prelude, contains('0xefcdab89'));
    expect(prelude, contains('0x98badcfe'));
    expect(prelude, contains('0x10325476'));
    expect(prelude, contains('0xc3d2e1f0'));
  });

  test('digest() 无参返回字节数组，且支持 toString(encoding)', () {
    // 官方 SDK 的用法是 digest().toString('hex')：
    // 若 digest() 直接返回 Uint8Array，Uint8Array.toString 会忽略参数，
    // 得到 "123,45,..." 这样的逗号串，导致 QQ 签名全部失败。
    expect(prelude, contains('function __mintDigestBytes(bytes)'));
    expect(prelude, contains('if (!enc) return __mintDigestBytes(bytes);'));
    expect(prelude, contains("out.toString = function(encoding)"));
    expect(prelude, contains("if (enc === 'hex') return __bytesToHexLocal(out);"));
    expect(prelude, contains("if (enc === 'base64') return __bytesToBase64Local(out);"));
  });

  test('摘要编码覆盖 hex / base64 / base64url / latin1 / utf8', () {
    expect(prelude, contains('function __bytesToHexLocal(bytes)'));
    expect(prelude, contains('function __bytesToBase64Local(bytes)'));
    expect(prelude, contains('function __bytesToBase64UrlLocal(bytes)'));
    expect(prelude, contains('function __bytesToLatin1Local(bytes)'));
    expect(prelude, contains('function __bytesToUtf8Local(bytes)'));
  });

  test('createDecipheriv 存在（AES-128-ECB/CBC 解密）', () {
    expect(prelude, contains('createDecipheriv'));
    expect(prelude, contains('function __aesDecryptSync('));
    // 等价逆密码（NIST SP 800-38A F.6.5）：复用正向 key schedule，
    // 轮密钥按 w[Nr] → w[Nr-1] → … → w[0] 逆序使用。
    expect(prelude, contains('function __aesDecryptBlock(block, sched)'));
    expect(prelude, isNot(contains('function __aesExpandDecryptKey')));
  });

  test('AES 加密不污染调用方传入的 IV', () {
    // 网易云 weapi 双层 AES 共享同一个 IV：若加密时就地改写 IV，
    // 内层结束后外层再加密就会得到错误结果（表现为 "try max num"）。
    expect(prelude, contains('function __aesEncryptSync(data, mode, key, iv)'));
    expect(prelude, isNot(contains('iv.set(')));
  });
}
