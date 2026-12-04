/// 极简 JavaScript 词法扫描器。
///
/// 目的不是完整解析 JavaScript，而是把源码切成「可执行代码」与
/// 「字符串 / 模板 / 注释 / 正则」两类区域，让 [V2SourcePatcher] 能
/// 精确改写代码区、同时保持字面量原样。
///
/// 覆盖范围：
/// - 单引号 / 双引号字符串（含转义）；
/// - 模板字符串（`` ` ``），并递归扫描 `${...}` 内的代码；
/// - 行注释 / 块注释；
/// - 正则字面量（按「前一个 token 是否能结束表达式」判定除号 vs 正则）；
/// - 数字（含 BigInt 后缀）、标识符、标点。
class JsSourceScanner {
  JsSourceScanner(this.source) {
    _length = source.length;
    _scanCode();
  }

  final String source;
  final List<JsToken> tokens = <JsToken>[];

  late final int _length;
  int _pos = 0;

  /// 上一个 token 是否能结束一个表达式（用于判定 `/` 是除号还是正则）。
  bool _canEndExpression = false;

  /// 上一个 token 是否是 `if/while/for/with` 的语句右括号（其后 `/` 是正则）。
  bool _afterStatementParen = false;

  /// 上一个 token 是否是 `if/while/for/with` 关键字（其后 `(` 是语句括号）。
  bool _lastWasStatementKeyword = false;

  /// `(` 的来源栈：true 表示该括号属于 if/while/for/with 语句。
  final List<bool> _parenStack = <bool>[];

  /// 这些关键字之后不能结束表达式，其后的 `/` 视作正则起始。
  static const Set<String> _nonValueKeywords = <String>{
    'return', 'typeof', 'instanceof', 'in', 'of', 'new', 'delete', 'void',
    'throw', 'case', 'do', 'else', 'yield', 'await',
  };

  /// 这些关键字后面如果出现 `(`，则是声明而非调用，不能把 `BigInt` 改名。
  static const Set<String> _declarationKeywords = <String>{
    'var', 'let', 'const', 'function', 'class',
  };

  /// token 文本是否等于给定字符串（不分配临时字符串）。
  bool matches(JsToken token, String text) {
    if (token.end - token.start != text.length) return false;
    return source.startsWith(text, token.start);
  }

  /// token 文本（仅在需要时调用）。
  String textOf(JsToken token) => source.substring(token.start, token.end);

  /// 标识符 token 是否为指定名字。
  bool isIdentifier(JsToken token, String name) =>
      token.kind == JsTokenKind.identifier && matches(token, name);

  /// 标点 token 是否为指定字符。
  bool isPunctuator(JsToken token, String symbol) =>
      token.kind == JsTokenKind.punctuator && matches(token, symbol);

  /// `token` 之前的关键字 token（用于 `BigInt` 声明保护）。
  JsToken? previousOf(List<JsToken> list, int index) =>
      index > 0 ? list[index - 1] : null;

  /// 关键字是否出现在声明位置（`var BigInt` / `function BigInt` 等）。
  bool isDeclarationContext(List<JsToken> list, int index) {
    final prev = previousOf(list, index);
    if (prev == null || prev.kind != JsTokenKind.identifier) return false;
    for (final kw in _declarationKeywords) {
      if (matches(prev, kw)) return true;
    }
    return false;
  }

  int _charAt([int offset = 0]) {
    final i = _pos + offset;
    return i < _length ? source.codeUnitAt(i) : -1;
  }

  void _add(JsTokenKind kind, int start, int end, {bool bigInt = false}) {
    tokens.add(JsToken(kind, start, end, bigInt: bigInt));
    _afterStatementParen = false;
    _lastWasStatementKeyword = false;
  }

  void _scanCode({bool inTemplateSubstitution = false}) {
    var braceDepth = 0;
    while (_pos < _length) {
      final c = source.codeUnitAt(_pos);

      // 空白与 BOM
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0B ||
          c == 0x0C || c == 0xFEFF) {
        _pos++;
        continue;
      }

      // 注释
      if (c == 0x2F && _charAt(1) == 0x2F) {
        _scanLineComment();
        continue;
      }
      if (c == 0x2F && _charAt(1) == 0x2A) {
        _scanBlockComment();
        continue;
      }

      // 字符串
      if (c == 0x27 || c == 0x22) {
        _scanString(c);
        continue;
      }

      // 模板字符串
      if (c == 0x60) {
        _scanTemplate();
        continue;
      }

      // 数字
      if (_isDigit(c)) {
        _scanNumber();
        continue;
      }

      // 标识符 / 关键字
      if (_isIdentStart(c)) {
        _scanIdentifier();
        continue;
      }

      // 除号或正则
      if (c == 0x2F) {
        _scanSlash();
        continue;
      }

      // 模板替换的结束 `}` 交回模板扫描器处理。
      if (c == 0x7D && inTemplateSubstitution && braceDepth == 0) {
        return;
      }

      if (c == 0x7B) {
        braceDepth++;
      } else if (c == 0x7D) {
        braceDepth--;
      }

      _scanPunctuator();
    }
  }

  void _scanPunctuator() {
    final start = _pos;
    final c = source.codeUnitAt(_pos);

    // 左括号
    if (c == 0x28) {
      _parenStack.add(_lastWasStatementKeyword);
      _pos++;
      _add(JsTokenKind.punctuator, start, _pos);
      _canEndExpression = false;
      return;
    }
    // 右括号
    if (c == 0x29) {
      _pos++;
      _add(JsTokenKind.punctuator, start, _pos);
      _afterStatementParen =
          _parenStack.isNotEmpty && _parenStack.removeLast();
      _canEndExpression = true;
      return;
    }
    // 花括号
    if (c == 0x7B || c == 0x7D) {
      _pos++;
      _add(JsTokenKind.punctuator, start, _pos);
      _canEndExpression = true;
      return;
    }

    // 可选链 `?.`（`?` 后接数字时不是可选链）
    if (c == 0x3F && _charAt(1) == 0x2E && !_isDigit(_charAt(2))) {
      _pos += 2;
      _add(JsTokenKind.punctuator, start, _pos);
      _canEndExpression = false;
      return;
    }

    // 复合运算符
    const twoCharOps = <String>{
      '++', '--', '=>', '==', '!=', '<=', '>=', '&&', '||', '??', '+=', '-=',
      '*=', '/=', '%=', '&=', '|=', '^=', '**', '<<', '>>',
    };
    if (_pos + 1 < _length) {
      final two = source.substring(_pos, _pos + 2);
      if (twoCharOps.contains(two)) {
        _pos += 2;
        _add(JsTokenKind.punctuator, start, _pos);
        _canEndExpression = two == '++' || two == '--';
        return;
      }
    }

    _pos++;
    _add(JsTokenKind.punctuator, start, _pos);
    _canEndExpression = false;
  }

  void _scanLineComment() {
    final start = _pos;
    _pos += 2;
    while (_pos < _length) {
      final c = source.codeUnitAt(_pos);
      if (c == 0x0A || c == 0x0D) break;
      _pos++;
    }
    _add(JsTokenKind.comment, start, _pos);
  }

  void _scanBlockComment() {
    final start = _pos;
    _pos += 2;
    while (_pos < _length) {
      if (source.codeUnitAt(_pos) == 0x2A && _charAt(1) == 0x2F) {
        _pos += 2;
        break;
      }
      _pos++;
    }
    _add(JsTokenKind.comment, start, _pos);
  }

  void _scanString(int quote) {
    final start = _pos;
    _pos++;
    while (_pos < _length) {
      final c = source.codeUnitAt(_pos);
      if (c == 0x5C) {
        _pos += 2;
        continue;
      }
      if (c == quote) {
        _pos++;
        break;
      }
      if (c == 0x0A || c == 0x0D) break; // 未闭合字符串
      _pos++;
    }
    _add(JsTokenKind.string, start, _pos);
    _canEndExpression = true;
  }

  void _scanTemplate() {
    _pos++; // 跳过起始 `
    while (_pos < _length) {
      final chunkStart = _pos;
      while (_pos < _length) {
        final c = source.codeUnitAt(_pos);
        if (c == 0x5C) {
          _pos += 2;
          continue;
        }
        if (c == 0x60) break; // 结束 `
        if (c == 0x24 && _charAt(1) == 0x7B) break; // ${
        _pos++;
      }
      if (_pos > chunkStart) {
        _add(JsTokenKind.template, chunkStart, _pos);
      }
      if (_pos >= _length) return;
      if (source.codeUnitAt(_pos) == 0x60) {
        _pos++;
        _canEndExpression = true;
        return;
      }
      // `${`：递归扫描其中的代码
      _pos += 2;
      _scanCode(inTemplateSubstitution: true);
      if (_pos < _length && source.codeUnitAt(_pos) == 0x7D) {
        _pos++; // 吃掉替换表达式的 `}`
      }
    }
  }

  void _scanNumber() {
    final start = _pos;
    var bigInt = false;
    if (source.codeUnitAt(_pos) == 0x30) {
      final next = _charAt(1);
      if (next == 0x78 || next == 0x58) {
        // 0x
        _pos += 2;
        while (_pos < _length &&
            (_isHexDigit(source.codeUnitAt(_pos)) ||
                source.codeUnitAt(_pos) == 0x5F)) {
          _pos++;
        }
      } else if (next == 0x6F || next == 0x4F) {
        // 0o
        _pos += 2;
        while (_pos < _length &&
            ((source.codeUnitAt(_pos) >= 0x30 &&
                    source.codeUnitAt(_pos) <= 0x37) ||
                source.codeUnitAt(_pos) == 0x5F)) {
          _pos++;
        }
      } else if (next == 0x62 || next == 0x42) {
        // 0b
        _pos += 2;
        while (_pos < _length &&
            (source.codeUnitAt(_pos) == 0x30 ||
                source.codeUnitAt(_pos) == 0x31 ||
                source.codeUnitAt(_pos) == 0x5F)) {
          _pos++;
        }
      } else {
        _pos++;
        while (_pos < _length &&
            (_isDigit(source.codeUnitAt(_pos)) ||
                source.codeUnitAt(_pos) == 0x5F)) {
          _pos++;
        }
      }
    } else {
      while (_pos < _length &&
          (_isDigit(source.codeUnitAt(_pos)) ||
              source.codeUnitAt(_pos) == 0x5F)) {
        _pos++;
      }
      if (_charAt() == 0x2E) {
        _pos++;
        while (_pos < _length &&
            (_isDigit(source.codeUnitAt(_pos)) ||
                source.codeUnitAt(_pos) == 0x5F)) {
          _pos++;
        }
      }
      final e = _charAt();
      if (e == 0x65 || e == 0x45) {
        final save = _pos;
        _pos++;
        final sign = _charAt();
        if (sign == 0x2B || sign == 0x2D) _pos++;
        if (_isDigit(_charAt())) {
          while (_pos < _length && _isDigit(source.codeUnitAt(_pos))) {
            _pos++;
          }
        } else {
          _pos = save;
        }
      }
    }
    // BigInt 后缀 `n`
    if (_charAt() == 0x6E) {
      _pos++;
      bigInt = true;
    }
    _add(JsTokenKind.number, start, _pos, bigInt: bigInt);
    _canEndExpression = true;
  }

  void _scanIdentifier() {
    final start = _pos;
    _pos++;
    while (_pos < _length && _isIdentPart(source.codeUnitAt(_pos))) {
      _pos++;
    }
    final text = source.substring(start, _pos);
    _add(JsTokenKind.identifier, start, _pos);
    _canEndExpression = !_nonValueKeywords.contains(text);
    _lastWasStatementKeyword =
        text == 'if' || text == 'while' || text == 'for' || text == 'with';
  }

  void _scanSlash() {
    final canBeRegex = !_canEndExpression || _afterStatementParen;
    _afterStatementParen = false;
    if (!canBeRegex) {
      final start = _pos;
      _pos++;
      _add(JsTokenKind.punctuator, start, _pos);
      _canEndExpression = false;
      return;
    }
    final start = _pos;
    _pos++; // '/'
    var inClass = false;
    while (_pos < _length) {
      final c = source.codeUnitAt(_pos);
      if (c == 0x5C) {
        _pos += 2;
        continue;
      }
      if (c == 0x0A || c == 0x0D) break; // 正则未闭合
      if (c == 0x5B) {
        inClass = true;
      } else if (c == 0x5D) {
        inClass = false;
      } else if (c == 0x2F && !inClass) {
        _pos++;
        break;
      }
      _pos++;
    }
    while (_pos < _length && _isIdentPart(source.codeUnitAt(_pos))) {
      _pos++;
    }
    _add(JsTokenKind.regexp, start, _pos);
    _canEndExpression = true;
  }

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  static bool _isHexDigit(int c) =>
      _isDigit(c) ||
      (c >= 0x41 && c <= 0x46) ||
      (c >= 0x61 && c <= 0x66);

  static bool _isIdentStart(int c) =>
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x5F ||
      c == 0x24 ||
      c >= 0x80;

  static bool _isIdentPart(int c) => _isIdentStart(c) || _isDigit(c);
}

/// 词法单元类型。
enum JsTokenKind {
  identifier,
  number,
  string,
  template,
  comment,
  regexp,
  punctuator,
}

/// 词法单元（位置为源码中的字符下标）。
class JsToken {
  const JsToken(this.kind, this.start, this.end, {this.bigInt = false});

  final JsTokenKind kind;
  final int start;
  final int end;

  /// 数字 token 是否带 BigInt 后缀 `n`。
  final bool bigInt;

  int get length => end - start;
}
