/// 针对 flutter_js QuickJS 的 v2 制品源码补丁。
///
/// 问题：CeruMusic v2 制品里包含 BigInt 字面量（如 `2654435769n`，来自
/// 咪咕 MRC 歌词解密与 buffer polyfill）。flutter_js 0.8.7 内置的 QuickJS
/// 未启用 BigInt，解析阶段直接抛 `SyntaxError: invalid number literal`，
/// 插件根本无法加载。
///
/// 处理策略：
/// 1. 把所有 BigInt 数字字面量的 `n` 后缀去掉，并把 `BigInt(...)` 换成
///    `Number(...)`，让源码可被 QuickJS 解析（这些位置大多来自通用 buffer
///    polyfill，运行时不会被音源调用）；
/// 2. 把真正依赖 BigInt 的咪咕 MRC TEA 解密整段替换为等价的「两个 32 位字」
///    实现，保证歌词解密结果正确。
class V2SourcePatcher {
  static String patch(String code) {
    var patched = code;

    // 1) 去 BigInt 语法。注意顺序：先处理字面量，再处理构造函数。
    patched = patched.replaceAllMapped(
      RegExp(r'(\d+)n\b'),
      (match) => match.group(1) ?? '',
    );
    patched = patched.replaceAll('BigInt(', 'Number(');

    // 2) 替换 MRC 解密整段（从 DELTA 声明到 decrypt 函数之前）。
    final mrcPattern = RegExp(
      r'var DELTA = 2654435769;[\s\S]*?(?=var decrypt = \(data\) => \{)',
    );
    if (mrcPattern.hasMatch(patched)) {
      patched = patched.replaceFirst(mrcPattern, _mrcReplacement);
    }

    // 3) 洛雪兼容环境的 tracks.resolve：当 LX 音源因自身版本检查异步化、
    //    尚未 send('inited')（providers 为空）时，不要直接判定 UNSUPPORTED。
    //    继续把 quality 传给 Guest，由 Guest 自己决定是否支持。
    final resolvePattern = RegExp(
      r'const capability = selected\.providers\.find\(\(provider\) => provider\.id === source\);\s*'
      r'if \(!capability\) return ctx\.playback\.failure\(\{ code: "UNSUPPORTED",[^\n]*\}\);\s*'
      r'const useQuality = quality \|\| capability\.qualities\.at\(-1\);\s*'
      r'if \(!useQuality \|\| !capability\.qualities\.includes\(useQuality\)\) return ctx\.playback\.failure\(\{ code: "UNSUPPORTED",[^\n]*\}\);',
    );
    if (resolvePattern.hasMatch(patched)) {
      patched = patched.replaceFirst(
        resolvePattern,
        'const capability = selected.providers.find((provider) => provider.id === source);\n'
        '      const useQuality = quality || (capability && capability.qualities.length ? capability.qualities.at(-1) : "320k");',
      );
    }

    // 4) 酷狗歌词接口用的是明文 http（lyrics.kugou.com）。
    //    明文域名在运营商网络/公共 WiFi 下常被直接阻断，表现为 connect 超时；
    //    插件的 searchLyric/download 对非 200 会重试 6 次，一次歌词请求就能把
    //    30s 的插件调用预算耗尽，最终「有歌无词」。
    //    酷狗的 https 端点与 http 完全等价，这里统一升级为 https。
    patched = patched.replaceAll(
      'http://lyrics.kugou.com/',
      'https://lyrics.kugou.com/',
    );

    return patched;
  }

  static const String _mrcReplacement = r'''
  // [MintMusic patch] 原实现依赖 BigInt，QuickJS 不支持；改为双 32 位字运算。
  var DELTA = 2654435769;
  var MIN_LENGTH = 32;
  var keyArr = [
    27303562373562475, 18014862372307051, 22799692160172081,
    34058940340699235, 30962724186095721, 27303523720101991,
    27303523720101998, 31244139033526382, 28992395054481524
  ];
  var __MINT_DELTA = [0x9e3779b9, 0x9e3779b9];
  function __u64(hi, lo) { return [hi >>> 0, lo >>> 0]; }
  function __u64FromNumber(n) {
    return [Math.floor(n / 4294967296) >>> 0, n >>> 0];
  }
  function __u64Xor(a, b) { return [a[0] ^ b[0], a[1] ^ b[1]]; }
  function __u64Add(a, b) {
    var loSum = a[1] + b[1];
    return [(a[0] + b[0] + (loSum >= 4294967296 ? 1 : 0)) >>> 0, loSum >>> 0];
  }
  function __u64Sub(a, b) {
    return [
      (a[0] - b[0] - (a[1] < b[1] ? 1 : 0)) >>> 0,
      (a[1] - b[1]) >>> 0
    ];
  }
  function __u64Shl(a, n) {
    if (n >= 64) return [0, 0];
    if (n >= 32) return [(a[1] << (n - 32)) >>> 0, 0];
    if (n === 0) return a;
    return [
      (((a[0] << n) | (a[1] >>> (32 - n))) >>> 0),
      ((a[1] << n) >>> 0)
    ];
  }
  function __u64Shr(a, n) {
    if (n >= 64) return [0, 0];
    if (n >= 32) return [0, a[0] >>> (n - 32)];
    if (n === 0) return a;
    return [
      a[0] >>> n,
      (((a[1] >>> n) | (a[0] << (32 - n))) >>> 0)
    ];
  }
  function __u64IsZero(a) { return a[0] === 0 && a[1] === 0; }
  function __u64MulSmall(a, n) {
    var lo = a[1] * n;
    var carry = Math.floor(lo / 4294967296);
    return [(a[0] * n + carry) >>> 0, lo >>> 0];
  }
  var __mintKeyArr = keyArr.map(__u64FromNumber);

  var teaDecrypt = (data, key) => {
    const length = data.length;
    if (length < 1) return data;
    let j2 = data[0];
    let j3 = __u64MulSmall(__MINT_DELTA, 6 + Math.floor(52 / length));
    while (true) {
      const j4 = j3;
      if (__u64IsZero(j4)) break;
      const j5 = __u64Shr(j4, 2)[1] & 3;
      let j6 = length;
      while (true) {
        j6--;
        if (j6 > 0) {
          const j7 = data[j6 - 1];
          const kidx = (3 & j6) ^ j5;
          const c = __u64Add(__u64Xor(j2, j4), __u64Xor(j7, key[kidx]));
          const f = __u64Add(
            __u64Xor(__u64Shr(j7, 5), __u64Shl(j2, 2)),
            __u64Xor(__u64Shr(j2, 3), __u64Shl(j7, 4))
          );
          j2 = __u64Sub(data[j6], __u64Xor(c, f));
          data[j6] = j2;
        } else break;
      }
      const j8 = data[length - 1];
      const kidx = (3 & j6) ^ j5;
      const c = __u64Add(__u64Xor(key[kidx], j8), __u64Xor(j2, j4));
      const f = __u64Add(
        __u64Xor(__u64Shr(j8, 5), __u64Shl(j2, 2)),
        __u64Xor(__u64Shr(j2, 3), __u64Shl(j8, 4))
      );
      j2 = __u64Sub(data[0], __u64Xor(c, f));
      data[0] = j2;
      j3 = __u64Sub(j4, __MINT_DELTA);
    }
    return data;
  };
  var longArrToString = (data) => {
    const arrayList = [];
    for (const j of data) arrayList.push(longToBytes(j).toString("utf16le"));
    return arrayList.join("");
  };
  var longToBytes = (l) => {
    const result = import_buffer9.Buffer.alloc(8);
    var hi = l[0], lo = l[1];
    for (var i = 0; i < 4; i++) { result[i] = lo & 255; lo = lo >>> 8; }
    for (var i = 4; i < 8; i++) { result[i] = hi & 255; hi = hi >>> 8; }
    return result;
  };
  var toBigintArray = (data) => {
    const length = Math.floor(data.length / 16);
    const jArr = Array(length);
    for (let i = 0; i < length; i++) {
      const chunk = data.substring(i * 16, i * 16 + 16);
      jArr[i] = __u64(
        parseInt(chunk.substring(0, 8), 16) >>> 0,
        parseInt(chunk.substring(8, 16), 16) >>> 0
      );
    }
    return jArr;
  };
  var MAX = 9223372036854775807;
  var MIN = -9223372036854775808;
  var toLong = (str) => Number(str);
  keyArr = __mintKeyArr;
''';
}
