import 'js_source_scanner.dart';

/// 针对 flutter_js QuickJS 的 v2 制品源码补丁。
///
/// 问题一：CeruMusic v2 制品里包含 BigInt 字面量（如 `2654435769n`，来自
/// 咪咕 MRC 歌词解密与 buffer polyfill）。flutter_js 0.8.7 内置的 QuickJS
/// 未启用 BigInt，解析阶段直接抛 `SyntaxError: invalid number literal`，
/// 插件根本无法加载。
///
/// 处理策略：
/// 1. 把 BigInt 数字字面量的 `n` 后缀去掉，并把 `BigInt(...)` 换成
///    `Number(...)`，让源码可被 QuickJS 解析（这些位置大多来自通用 buffer
///    polyfill，运行时不会被音源调用）；
/// 2. 把真正依赖 BigInt 的咪咕 MRC TEA 解密整段替换为等价的「两个 32 位字」
///    实现，保证歌词解密结果正确。
///
/// 问题二（字符串被误伤）：BigInt 改写必须区分「代码」与「字面量」。
/// 早期实现用 `RegExp(r'(\d+)n\b')` 全局替换，会把字符串里的内容一起改掉，
/// 例如 base64 资源 `...WX7n+eexeSw...` 被截成 `...WX7+eexeSw...`，
/// 最终在 `decodeURIComponent` 处抛 `malformed UTF-8`；混淆器的字符串表
/// （如 `'ZN0n'`）被改后同样会解出错误内容。现在改为按 [JsSourceScanner]
/// 给出的词法边界改写，只动代码区。
///
/// 问题三（QuickJS 的 `await` 词法缺陷）：QuickJS 2021-03-27 在词法阶段
/// 用「当前正在解析的函数」判断 `await` 是否为关键字，而嵌套函数体的右花括号
/// 之后的 token 仍是在内层函数上下文中读入的。于是
/// `async function o(){ function g(){} await 1; }` 里的 `await` 被当成普通
/// 标识符（TOK_IDENT），随后 `await 1` 解析失败并抛
/// `SyntaxError: expecting ';'`。V8 对同样的代码是正常接受的。
///
/// 处理策略：在「`}` 紧跟 `await`」的位置补一个 `;`。该 `;` 让解析器先
/// 消费掉一个与函数上下文无关的 token，等读到 `await` 时已经回到外层
/// async 函数，`await` 重新被识别为关键字。补出来的 `;` 是空语句
/// （EmptyStatement），不改变任何运行时语义。
class V2SourcePatcher {
  static String patch(String code) {
    var patched = code;

    // 1) 去 BigInt 语法（只改代码区，字面量保持原样）。
    patched = _rewriteBigInt(patched);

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

    // 5) 修复 QuickJS 的 `await` 词法缺陷（必须在其它替换之后做，
    //    因为前面的替换会改变偏移量）。
    patched = _fixAwaitAfterBlockEnd(patched);

    return patched;
  }

  /// 去掉 BigInt 字面量的 `n` 后缀，并把 `BigInt(...)` 换成 `Number(...)`。
  ///
  /// 只改写代码区：字符串、模板字面量、注释、正则里的内容保持原样。
  static String _rewriteBigInt(String code) {
    final scanner = JsSourceScanner(code);
    final tokens = scanner.tokens;
    final edits = <_TextEdit>[];

    // 源码里自己声明过 BigInt（var BigInt / function BigInt / class BigInt）时，
    // 那是用户自定义符号，改名会破坏语义。
    final hasOwnBigInt = _declaresBigInt(scanner, tokens);

    for (var i = 0; i < tokens.length; i++) {
      final token = tokens[i];

      if (token.kind == JsTokenKind.number) {
        if (token.bigInt) {
          // BigInt 后缀 `n` 一定是最后一个字符。
          edits.add(_TextEdit(token.end - 1, token.end, ''));
        }
        continue;
      }

      if (!scanner.isIdentifier(token, 'BigInt')) continue;
      if (hasOwnBigInt) continue;

      // 只有「调用」形式的 BigInt(...) 才需要改名。
      final next = i + 1 < tokens.length ? tokens[i + 1] : null;
      if (next == null || !scanner.isPunctuator(next, '(')) continue;

      // `obj.BigInt(...)` 是成员访问，改名会改变语义。
      final prev = scanner.previousOf(tokens, i);
      if (prev != null && scanner.isPunctuator(prev, '.')) continue;

      // `var BigInt = ...` / `function BigInt(...)` 是自定义声明，不能改名。
      if (scanner.isDeclarationContext(tokens, i)) continue;

      edits.add(_TextEdit(token.start, token.end, 'Number'));
    }

    return _applyEdits(code, edits);
  }

  /// 源码里是否声明过名为 `BigInt` 的绑定。
  static bool _declaresBigInt(JsSourceScanner scanner, List<JsToken> tokens) {
    for (var i = 0; i + 1 < tokens.length; i++) {
      final token = tokens[i];
      if (token.kind != JsTokenKind.identifier) continue;
      if (!scanner.matches(token, 'var') &&
          !scanner.matches(token, 'let') &&
          !scanner.matches(token, 'const') &&
          !scanner.matches(token, 'function') &&
          !scanner.matches(token, 'class')) {
        continue;
      }
      if (scanner.isIdentifier(tokens[i + 1], 'BigInt')) return true;
    }
    return false;
  }

  /// 修复 QuickJS 2021-03-27 的 `await` 词法缺陷。
  ///
  /// 当 `await` 紧跟在一个 `}` 之后时，解析器读入 `await` 时仍处于刚刚结束
  /// 的嵌套函数上下文，`await` 会被当成普通标识符。补一个 `;` 可以让解析器
  /// 先消费掉一个与函数上下文无关的 token。
  ///
  /// 插入的 `;` 是空语句（EmptyStatement），不改变语义：
  /// `await` 前面是 `}` 时必然处于语句起始位置（`}` 之后不可能再续接同一个
  /// 表达式），所以不会把 `if/else/while/for` 的单语句体顶掉；
  /// `}` 也不可能是一个尚未闭合的 `if` 体（那样 `else` 会紧跟其后，
  /// 而 `await` 前面就不是 `}`）。
  static String _fixAwaitAfterBlockEnd(String code) {
    final scanner = JsSourceScanner(code);
    // 注释不是代码 token，计算「前一个 token」时要跳过。
    final tokens = scanner.tokens
        .where((token) => token.kind != JsTokenKind.comment)
        .toList(growable: false);

    final edits = <_TextEdit>[];
    for (var i = 1; i < tokens.length; i++) {
      final token = tokens[i];
      if (!scanner.isIdentifier(token, 'await')) continue;
      if (!scanner.isPunctuator(tokens[i - 1], '}')) continue;
      edits.add(_TextEdit(token.start, token.start, ';'));
    }

    return _applyEdits(code, edits);
  }

  /// 按位置顺序应用编辑（编辑点互不重叠）。
  static String _applyEdits(String code, List<_TextEdit> edits) {
    if (edits.isEmpty) return code;
    edits.sort((a, b) => a.start.compareTo(b.start));
    final buffer = StringBuffer();
    var cursor = 0;
    for (final edit in edits) {
      if (edit.start < cursor) continue; // 防御：跳过重叠编辑
      buffer.write(code.substring(cursor, edit.start));
      buffer.write(edit.replacement);
      cursor = edit.end;
    }
    buffer.write(code.substring(cursor));
    return buffer.toString();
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
      (a[0] - b[0] - (a[1] < b[1] ? 1 : 0)) >>> 0, b[1] >>> 0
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
    if (n >= 32) return [a[0] >>> (n - 32), 0];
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

/// 一处文本替换（半开区间 [start, end)）。
class _TextEdit {
  const _TextEdit(this.start, this.end, this.replacement);

  final int start;
  final int end;
  final String replacement;
}
